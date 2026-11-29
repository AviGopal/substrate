import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
const NS = process.env.SURREALDB_NAMESPACE || "activity-system";
const DB = process.env.SURREALDB_DATABASE || "learning_loop";
const PASS = process.env.SURREALDB_PASSWORD || process.env.SURREAL_PASS || "";
const USER = process.env.SURREALDB_USERNAME || "root";
const SQL_URL = (process.env.SURREALDB_URL || "http://127.0.0.1:8000").replace(/\/$/, "") + "/sql";
const DEV = process.env.DEV_VESSEL_ENDPOINT || process.env.DEVELOPMENT_VESSEL_URL || "http://127.0.0.1:8090";
const KEY = process.env.SUBSTRATE_ADMIN_KEY || process.env.METABOB_API_KEY || "";
const sqlAuth = "Basic " + Buffer.from(`${USER}:${PASS}`).toString("base64");
const VESSEL_TREE = "/vessels";
const IDLE_WINDOW_SEC = 2 * 3600;
const BINDINGS: Array<{ table: string; timeCol: string; maxLagSec: number; reader: string; edit_site?: string; severity?: string }> = [{
    table: "decision_outcome", timeCol: "executed_at", maxLagSec: 3600, reader: "activity-api /decision-calibration + universal per-execution reach capture (migration 202)",
    edit_site: "repos/activity-api/src/lib/decision-credit.ts", }, ];
async function sql<T = any>(q: string): Promise<T[]> {
  const r = await fetch(SQL_URL, {
    method: "POST", headers: { Accept: "application/json", "Surreal-NS": NS, "Surreal-DB": DB, Authorization: sqlAuth, "Content-Type": "text/plain" }, body: q, });
  const j = (await r.json()) as Array<{ status: string; result: T[] }>;
  const last = j[j.length - 1];
  if (!last || last.status !== "OK") throw new Error(`sql failed: ${JSON.stringify(j).slice(0, 200)}`);
  return last.result; }
async function newestOf(table: string, timeCol: string): Promise<number | null> {
  const rows = await sql<Record<string, unknown>>(`SELECT ${timeCol} FROM ${table} ORDER BY ${timeCol} DESC LIMIT 1;`);
  const v = rows?.[0]?.[timeCol];
  if (!v) return null;
  const t = Date.parse(String(v));
  return Number.isNaN(t) ? null : t; }
async function emitGap(id: string, category: string, summary: string, meta?: Record<string, unknown>): Promise<void> {
  const body = JSON.stringify({
    impulse: { pointer: { type: "substrateGap_write", gap: { id, category, source: "joint_liveness_detector", summary, status: "open", ...(meta ? { classification_metadata: meta } : {}) } } },
  });
  const r = await fetch(`${DEV}/v2/impulses/resolve`, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...(KEY ? { Authorization: `ApiKey ${KEY}` } : {}) },
    body, });
  if (!r.ok) console.error(`[joint-liveness] emitGap FAILED http=${r.status} id=${id} — detector fired but nothing is queryable`);
  else console.log(`[joint-liveness] gap filed: ${id}`);
}
type Cond = { path: string; op: "exists" | "missing" | "older_than_sec"; value?: number };
export type JointCheck = { shape: string; input?: Record<string, unknown>; field: string };
type JointBinding = { severity?: string; edit_site?: string; check?: JointCheck } & (| { name: string; kind: "sql_newest"; sql: string; maxLagSec: number; reader: string }
  | { name: string; kind: "gap_count"; where: Cond[]; min?: number; max?: number; reader: string }
  | { name: string; kind: "discovery_registered"; vesselIds: string[]; reader: string }
  | { name: string; kind: "discovery_health"; reader: string });
async function resolveShape(pointer: Record<string, unknown>): Promise<any> {
  const r = await fetch(`${DEV}/v2/impulses/resolve`, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...(KEY ? { Authorization: `ApiKey ${KEY}` } : {}) },
    body: JSON.stringify({ impulse: { pointer } }), signal: AbortSignal.timeout(60_000), });
  if (!r.ok) throw new Error(`resolve ${String(pointer.type)} http=${r.status}`);
  return r.json(); }
async function registeredBindings(): Promise<JointBinding[]> { const j = await resolveShape({ type: "poolImpulse", shape: "jointBinding" });
  const imps = (j?.body?.impulses ?? j?.content?.impulses ?? []) as Array<{ body?: unknown; status?: string }>;
  return imps.filter((i) => i && i.status !== "closed").map((i) => i.body as JointBinding).filter((b) => b && typeof b === "object" && typeof (b as { name?: unknown }).name === "string");
}
function atPath(o: unknown, path: string): unknown { let cur: unknown = o;
  for (const k of path.split(".")) { if (cur == null || typeof cur !== "object") return undefined; cur = (cur as Record<string, unknown>)[k]; }
  return cur; }
let openGapsCache: Array<Record<string, unknown>> | null = null;
async function openGaps(): Promise<Array<Record<string, unknown>>> { if (openGapsCache) return openGapsCache;
  const j = await resolveShape({ type: "substrateGap", status: "open", limit: 8000 });
  openGapsCache = (j?.body?.gaps ?? []) as Array<Record<string, unknown>>;
  return openGapsCache; }
let registryCache: Array<{ vesselId?: string; endpoint?: string }> | null = null;
async function registry(): Promise<Array<{ vesselId?: string; endpoint?: string }>> { if (registryCache) return registryCache;
  const disc = (process.env.DISCOVERY_VESSEL_ENDPOINT || "http://127.0.0.1:8100").replace(/\/$/, "");
  const r = await fetch(`${disc}/resolve`, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...(KEY ? { Authorization: `ApiKey ${KEY}` } : {}) },
    body: JSON.stringify({ pointer: { type: "vesselRegistry" } }), signal: AbortSignal.timeout(15_000), });
  if (!r.ok) throw new Error(`vesselRegistry http=${r.status}`);
  const j = (await r.json()) as { content?: { vessels?: Array<{ vesselId?: string; endpoint?: string }> } };
  registryCache = j?.content?.vessels ?? [];
  return registryCache; }
export function missingRegistrations(vesselIds: readonly string[], registryIds: readonly string[], expected: ReadonlySet<string> = new Set()): string[] {
  const ids = new Set(registryIds);
  return [...new Set(vesselIds)].filter((id) => !ids.has(id) && !expected.has(id)).sort(); }
const INVENTORY_PATHS = ["/workspace/substrate/fleet/vessels.inventory.json", "/usr/local/share/substrate/vessels.inventory.json"];
function inventoryLive(): unknown {
  for (const f of INVENTORY_PATHS) { try { return JSON.parse(readFileSync(f, "utf8")); } catch { /* absent/unreadable → try next */ } }
  return null; }
export function expectedUnregistered(inventory: unknown): Set<string> { const rows = (inventory as { vessels?: unknown } | null)?.vessels;
  const out = new Set<string>();
  if (!Array.isArray(rows)) return out;
  for (const r of rows as Array<Record<string, unknown>>) { if (r?.registers !== false) continue;
    if (typeof r.unit === "string" && r.unit.endsWith(".service")) out.add(r.unit.slice(0, -".service".length));
    if (typeof r.repo === "string" && r.repo.length > 0) out.add(r.repo); }
  return out; }
export const REGISTRY_OBSERVER = "discovery_vessel_registry_observer";
export const REGISTRATION_LOOP_LITERAL = "new DiscoveryRegistrationLoop(";
export function registrationEditSite(repo: string, root: string): { edit_site: string } | { edit_site_unset_reason: string } {
  const site = `repos/${repo}/src/index.ts`;
  let text: string;
  try { text = readFileSync(join(root, repo, "src", "index.ts"), "utf8"); } catch {
    return { edit_site_unset_reason: `${site} is not on the vessel tree (${root})` };
  }
  return text.includes(REGISTRATION_LOOP_LITERAL) ? { edit_site: site } : { edit_site_unset_reason: `${site} does not construct the shared DiscoveryRegistrationLoop` };
}
export function declaredEditSite(site: unknown, root: string): { edit_site: string } | { edit_site_unset_reason: string } | null {
  if (site === undefined || site === null) return null;
  const s = typeof site === "string" ? site.trim().replace(/:\d+$/, "") : "";
  const m = /^repos\/([^/]+)\/(.+)$/.exec(s);
  if (!m || m[2]!.split("/").includes("..")) return { edit_site_unset_reason: `the binding's edit_site ${JSON.stringify(site).slice(0, 120)} is not a repos/<vessel>/<path> file` };
  return existsSync(join(root, m[1]!, m[2]!)) ? { edit_site: s } : { edit_site_unset_reason: `the binding's edit_site ${s} is not on the vessel tree (${root})` };
}
export function declaredCheck(check: unknown): { check: JointCheck } | { reason: string } | null { if (check === undefined || check === null) return null;
  const c = check as Record<string, unknown>;
  const shape = typeof c?.shape === "string" ? c.shape.trim() : "";
  const field = typeof c?.field === "string" ? c.field.trim() : "";
  if (typeof check !== "object" || Array.isArray(check) || !shape || !field) return { reason: "the binding's check names no shape or no field" };
  if (shape.endsWith("_write")) return { reason: `the binding's check names a write shape (${shape}); a check is a read` };
  const input = c.input;
  if (input !== undefined && (input === null || typeof input !== "object" || Array.isArray(input))) return { reason: "the binding's check input is not an object" };
  return { check: { shape, field, ...(input !== undefined ? { input: input as Record<string, unknown> } : {}) } }; }
export function severedJointMeta(a: {
  name: string; kind: string; reader: string; reading: string; severity?: unknown;
  missing: string[] | null; armRead: number | null;
  editSite: { edit_site: string } | { edit_site_unset_reason: string } | null;
  check?: { check: JointCheck } | { reason: string } | null;
  declaredSite?: { edit_site: string } | { edit_site_unset_reason: string } | null;
}): Record<string, unknown> { const read = typeof a.armRead === "number" && a.armRead > 0;
  const decl = a.missing === null && a.check && "check" in a.check ? a.check.check : null;
  const armed = read && (a.missing !== null ? a.missing.length > 0 : decl !== null);
  const evidence = !armed ? null
    : a.missing !== null ? { shape: REGISTRY_OBSERVER, input: { vessel_ids: a.missing }, zero_field: "missing_count" }
    : { shape: decl!.shape, ...(decl!.input !== undefined ? { input: decl!.input } : {}), zero_field: decl!.field };
  const unmeasured = a.armRead === null ? "unmeasured" : a.armRead;
  return {
    detector: "joint_liveness_detector", joint: a.name, joint_kind: a.kind, reader: a.reader, reading: a.reading, ...(evidence
      ? { evidence_resolve: evidence }
      : {
        arming_skipped: a.missing !== null
          ? `the live ${REGISTRY_OBSERVER} read for ${a.missing.join(", ") || "(none)"} returned missing_count ${unmeasured}, not > 0, so the check would not be born present`
          : decl
            ? `the live ${decl.shape} read returned ${decl.field} ${unmeasured}, not > 0, so the declared check would not be born present; the reading is attached`
            : `no instrument returns a ${a.kind} joint's reading as a top-level field, so no check can be armed; the reading is attached${a.check && "reason" in a.check ? ` (${a.check.reason})` : " (the binding declares no check {shape, input?, field})"}`,
      }),
    ...(a.editSite ?? a.declaredSite ?? { edit_site_unset_reason: a.missing !== null ? `${a.missing.length} vessels unregistered, not one` : `a ${a.kind} joint names no registration call site and its binding declares no edit_site` }),
    ...(typeof a.severity === "string" && a.severity.trim() !== "" ? { severity: a.severity } : { severity_unset_reason: "the joint binding declares no severity" }), }; }
async function liveField(shape: string, input: Record<string, unknown> | undefined, field: string): Promise<number | null> {
  const j = await resolveShape({ ...(input ?? {}), type: shape });
  const n = (j?.body ?? j?.content)?.[field];
  return typeof n === "number" && Number.isFinite(n) ? n : null; }
const armRead = (vessels: string[]): Promise<number | null> => liveField(REGISTRY_OBSERVER, { vessel_ids: vessels }, "missing_count");
export async function evaluate(b: JointBinding, newestExec: number, nowMs: number, reg: typeof registry = registry, inventory: () => unknown = inventoryLive): Promise<string | null> {
  if (b.kind === "sql_newest") { const rows = await sql<{ t?: number }>(b.sql);
    const t = typeof rows?.[0]?.t === "number" ? (rows[0]!.t as number) * 1000 : null;
    const lagSec = t == null ? Infinity : (newestExec - t) / 1000;
    return lagSec > b.maxLagSec ? `newest record lags the newest execution by ${t == null ? "∞ (none)" : Math.round(lagSec) + "s"} (allowed ${b.maxLagSec}s)` : null;
  }
  if (b.kind === "gap_count") { const gaps = await openGaps();
    const n = gaps.filter((g) => b.where.every((c) => { const v = atPath(g, c.path);
      if (c.op === "exists") return v !== undefined && v !== null && v !== "";
      if (c.op === "missing") return v === undefined || v === null || v === "";
      const t = Date.parse(String(v ?? ""));
      return !Number.isNaN(t) && (nowMs - t) / 1000 > (c.value ?? 0);
    })).length;
    if (typeof b.min === "number" && n < b.min) return `${n} open gaps match (expected at least ${b.min})`;
    if (typeof b.max === "number" && n > b.max) return `${n} open gaps match (expected at most ${b.max})`;
    return null; }
  if (b.kind === "discovery_registered") { const ids = (await reg()).map((v) => String(v.vesselId ?? ""));
    const expected = expectedUnregistered(inventory());
    for (const id of missingRegistrations(b.vesselIds, ids).filter((v) => expected.has(v))) {
      console.log(`[joint-liveness] expected unregistered: ${id} (${b.name}): its inventory row says registers: false`);
    }
    const missing = missingRegistrations(b.vesselIds, ids, expected);
    return missing.length ? `not registered in discovery: ${missing.join(", ")}` : null;
  }
  if (b.kind === "discovery_health") { const dead: string[] = [];
    for (const v of await registry()) { if (!v.endpoint) continue;
      try {
        const r = await fetch(`${String(v.endpoint).replace(/\/$/, "")}/health`, { signal: AbortSignal.timeout(5_000) });
        if (!r.ok) dead.push(`${v.vesselId}@${v.endpoint} (http ${r.status})`);
      } catch { dead.push(`${v.vesselId}@${v.endpoint} (no answer)`); }
    }
    return dead.length ? `registered endpoints that do not answer /health: ${dead.join("; ")}` : null;
  }
  throw new Error(`unknown joint kind ${(b as { kind?: unknown }).kind}`);
}
async function main() { const nowRows = await sql<{ t: string }>("RETURN { t: <string> time::now() };");
  const nowMs = Date.parse(String(nowRows?.[0]?.t ?? "")) || 0;
  const newestExec = await newestOf("execution", "executed_at");
  if (newestExec == null) {
    await emitGap("joint-liveness-execution-has-no-freshness", "systematic_failure",
      "joint-liveness detector could not read a newest executed_at from `execution` — the ground-truth liveness table is empty or unreadable, so no reader-table freshness can be judged. Either a genuinely fresh boot or `execution` writes have severed.",
    );
    console.log("[joint-liveness] execution has no freshness; gap filed; exiting");
    return; }
  const fleetIdleSec = nowMs ? (nowMs - newestExec) / 1000 : 0;
  if (fleetIdleSec > IDLE_WINDOW_SEC) {
    console.log(`[joint-liveness] fleet idle (${Math.round(fleetIdleSec / 60)}min since last execution) — no severed-joint signal; skipping`);
    return; }
  let checked = 0;
  let severed = 0;
  for (const b of BINDINGS) { let newestX: number | null;
    try {
      newestX = await newestOf(b.table, b.timeCol);
    } catch (e) {
      console.error(`[joint-liveness] binding ${b.table}.${b.timeCol} query errored: ${(e as Error)?.message ?? e}`);
      continue; }
    checked++;
    const lagSec = newestX == null ? Infinity : (newestExec - newestX) / 1000;
    if (lagSec > b.maxLagSec) {
      severed++;
      const reading = `newest ${b.table}.${b.timeCol} lags live execution by ${newestX == null ? "∞ (empty)" : Math.round(lagSec) + "s"} (allowed ${b.maxLagSec}s)`;
      await emitGap(
        `severed-joint-${b.table}`,
        "systematic_failure",
        `Write->read joint SEVERED: \`${b.table}\` (read by ${b.reader}) has no write within ${b.maxLagSec}s of the newest \`execution\` row, while the fleet is active (last execution ${Math.round(fleetIdleSec)}s ago). Newest ${b.table}.${b.timeCol} lags live execution by ${newestX == null ? "∞ (empty)" : Math.round(lagSec) + "s"}. This is the frozen-table class (cf. activity_execution_traces frozen 42d). Repair: find the writer that stopped, or the reader pointed at a dead table, and reconnect it.`,
        severedJointMeta({ name: b.table, kind: "table_newest", reader: b.reader, reading, severity: b.severity, missing: null, armRead: null, editSite: null, declaredSite: declaredEditSite(b.edit_site, VESSEL_TREE) }),
      );
    } else {
      console.log(`[joint-liveness] ok: ${b.table} lag=${Math.round(lagSec)}s (<= ${b.maxLagSec}s)`);
    } }
  let registered: JointBinding[] = [];
  let registryReadable = true;
  try { registered = await registeredBindings(); } catch (e) {
    registryReadable = false;
    console.error(`[joint-liveness] jointBinding records unreadable: ${(e as Error)?.message ?? e}`);
  }
  for (const b of registered) { let detail: string | null;
    try { detail = await evaluate(b, newestExec, nowMs); } catch (e) {
      console.error(`[joint-liveness] joint ${b.name} (${b.kind}) unreadable: ${(e as Error)?.message ?? e}`);
      continue; }
    checked++;
    if (detail) {
      severed++;
      const missing = b.kind === "discovery_registered" ? missingRegistrations(b.vesselIds, (await registry()).map((v) => String(v.vesselId ?? "")), expectedUnregistered(inventoryLive())) : null;
      const check = missing === null ? declaredCheck(b.check) : null;
      const decl = check && "check" in check ? check.check : null;
      const read = missing && missing.length > 0 ? await armRead(missing).catch(() => null)
        : decl ? await liveField(decl.shape, decl.input, decl.field).catch(() => null) : null;
      const site = missing && missing.length === 1 ? registrationEditSite(missing[0]!, VESSEL_TREE) : null;
      const armedShape = missing !== null ? `${REGISTRY_OBSERVER} missing_count` : decl ? `${decl.shape} ${decl.field}` : null;
      await emitGap(
        `severed-joint-${b.name}`,
        "systematic_failure",
        `Registered joint SEVERED: ${b.name} (${b.kind}; read by ${b.reader}) — ${detail}. Fleet active (last execution ${Math.round(fleetIdleSec)}s ago). Repair the writer that stopped or the reader that lost its input, then this joint reads healthy on the next tick.`,
        severedJointMeta({ name: b.name, kind: b.kind, reader: b.reader, reading: detail, severity: b.severity, missing, armRead: read, editSite: site, check, declaredSite: declaredEditSite(b.edit_site, VESSEL_TREE) }),
      );
      console.log(`[joint-liveness] severed: ${b.name} (${b.kind}) ${armedShape && read !== null && read > 0 ? `armed ${armedShape}=${read}` : "unarmed"}`);
    } else {
      console.log(`[joint-liveness] ok: ${b.name} (${b.kind})`);
    } }
  const expected = BINDINGS.length + registered.length;
  if (checked < expected || !registryReadable) {
    await emitGap("joint-liveness-detector-checks-nothing", "systematic_failure",
      `joint-liveness detector ran with the fleet ACTIVE (last execution ${Math.round(fleetIdleSec)}s ago) but checked ${checked} of ${expected} bindings${registryReadable ? "" : " and could not read the jointBinding registry"}. Every joint it cannot check is a joint that can go silent unseen; it must gap on itself.`,
    ); }
  console.log(`[joint-liveness] done: fleet_active newest_exec_lag=${Math.round(fleetIdleSec)}s bindings=${expected} (seed ${BINDINGS.length} + registered ${registered.length}) checked=${checked} severed=${severed}`);
}
if (import.meta.main) {
  main().catch((e) => {
    console.error(`[joint-liveness] fatal: ${(e as Error)?.stack ?? e}`);
    process.exit(1); }); }
