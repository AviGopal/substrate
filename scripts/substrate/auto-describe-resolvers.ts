#!/usr/bin/env bun
const ENABLED = process.env.AUTO_DESCRIBE_RESOLVERS === "1";
const DISCOVERY = (process.env.DISCOVERY_VESSEL_ENDPOINT || "http://127.0.0.1:8100").replace(/\/$/, "");
const LLM = (process.env.LLM_VESSEL_ENDPOINT || "http://127.0.0.1:8220").replace(/\/$/, "");
const LLM_MODEL = process.env.AUTO_DESCRIBE_MODEL || "claude-haiku-4-5";
const API_KEY = process.env.METABOB_API_KEY || "";
const NS = process.env.SURREALDB_NAMESPACE || "activity-system";
const DB = process.env.SURREALDB_DATABASE || "learning_loop";
const PASS = process.env.SURREAL_PASS || process.env.SURREALDB_PASSWORD || "";
const USER = process.env.SURREALDB_USERNAME || "root";
const SQL_URL = (process.env.SURREALDB_URL || "http://127.0.0.1:8000").replace(/\/$/, "") + "/sql";
const sqlAuth = "Basic " + Buffer.from(`${USER}:${PASS}`).toString("base64");
const MAX_PER_TICK = parseInt(process.env.AUTO_DESCRIBE_MAX_PER_TICK || "5", 10);
export const DESCRIBER_VERSION = 2;
export const SWEEP_PER_RUN = 5;
const METRICS_DIR = "/workspace/metrics";
let LOG = `${METRICS_DIR}/auto-describe.jsonl`;
let CURSOR = `${METRICS_DIR}/auto-describe-cursor.json`;
const SKIP_PATTERNS: RegExp[] = [/tick/i, /lifecycle/i, /\bhook\b/i, /heartbeat/i, /register/i, /observer$/i, /sentinel/i, /_seed$/i, /^composedDeliverable_/, ];
export function shouldSkip(shape: string): boolean { return SKIP_PATTERNS.some((re) => re.test(shape)); }
const EFFECTS: Record<string, string> = { write: "writes", update: "updates", delete: "deletes", deprecate: "deprecates" };
export function effectOf(shape: string): { stem: string; effect: string } | null { const m = /^(.+?)(?:_(write|update|delete|deprecate)|(Write))$/.exec(shape);
  return m ? { stem: m[1], effect: m[2] ?? "write" } : null; }
export function objectWords(id: string): string[] { return id.replace(/([a-z0-9])([A-Z])/g, "$1 $2").split(/[^A-Za-z0-9]+/).map((w) => w.toLowerCase()).filter(Boolean); }
export function pairedWriteOf(shape: string, siblings: Record<string, string | null>): string | null { if (effectOf(shape)) return null;
  return Object.keys(siblings).filter((s) => effectOf(s)?.stem === shape).sort()[0] ?? null; }
export interface WriteAdvertisement {
  vessel: string | null;
  siblings: Record<string, string | null>; }
export function deriveWriteDescription(shape: string, ad: WriteAdvertisement): string | null { const eff = effectOf(shape);
  if (!eff || !ad.vessel) return null;
  const object = objectWords(eff.stem);
  if (object.length === 0) return null;
  const words = object.join(" ");
  const does = EFFECTS[eff.effect];
  const keeper = `the ${objectWords(ad.vessel).join(" ")} (${ad.vessel})`;
  let line = `${does} the ${words} kept by ${keeper}`;
  const readers = Object.entries(ad.siblings).filter(([s, d]) => s !== shape && d && !effectOf(s) && object.every((w) => objectWords(s).includes(w)))
    .sort(([a], [b]) => a.localeCompare(b));
  for (const [s, d] of readers) { const what = (d as string).replace(/\s+/g, " ").split(";")[0].trim().replace(/[.]+$/, "").slice(0, 100);
    const add = `${line.includes("; read back as ") ? ", " : "; read back as "}${s} (${what})`;
    if (line.length + add.length > 290) break;
    line += add; }
  return line; }
async function sql(query: string): Promise<any[]> {
  const r = await fetch(SQL_URL, {
    method: "POST", headers: {
      Accept: "application/json", "Surreal-NS": NS, "Surreal-DB": DB, Authorization: sqlAuth, "Content-Type": "text/plain", }, body: query, signal: AbortSignal.timeout(15000), });
  const j = JSON.parse(await r.text());
  return j.map((s: any) => s.result); }
interface CursorState { index: number }
async function readCursor(): Promise<CursorState> {
  try { const f = Bun.file(CURSOR);
    if (await f.exists()) return JSON.parse(await f.text());
  } catch { /* ignore */ }
  return { index: 0 }; }
async function writeCursor(s: CursorState): Promise<void> {
  try {
    await Bun.write(CURSOR, JSON.stringify(s));
  } catch { /* non-fatal */ } }
async function appendLog(entry: Record<string, unknown>): Promise<void> {
  try { const line = JSON.stringify({ ts: new Date().toISOString(), ...entry }) + "\n";
    const existing = (await Bun.file(LOG).exists()) ? await Bun.file(LOG).text() : "";
    await Bun.write(LOG, existing + line);
  } catch { /* non-fatal */ } }
async function fetchAdvertisedShapes(): Promise<string[]> {
  try {
    const r = await fetch(`${DISCOVERY}/registry/shapes`, { signal: AbortSignal.timeout(10000) });
    if (!r.ok) return [];
    const d = (await r.json()) as { shapes?: string[] };
    return Array.isArray(d.shapes) ? d.shapes : [];
  } catch (e) {
    await appendLog({ event: "fetch_advertised_failed", error: String(e) });
    return []; } }
async function fetchDescriptions(): Promise<Record<string, string> | null> {
  try {
    const r = await fetch(`${DISCOVERY}/registry/shape-descriptions`, { signal: AbortSignal.timeout(10000) });
    if (!r.ok) return null;
    const d = (await r.json()) as { shape_descriptions?: Record<string, string> };
    return d.shape_descriptions ?? {};
  } catch (e) {
    await appendLog({ event: "fetch_described_failed", error: String(e) });
    return null; } }
async function fetchAdvertisement(shape: string, described: Record<string, string>): Promise<WriteAdvertisement> { const ad: WriteAdvertisement = { vessel: null, siblings: {} };
  try {
    const r = await fetch(`${DISCOVERY}/resolve`, {
      method: "POST",
      headers: { "Content-Type": "application/json", ...(API_KEY ? { Authorization: `ApiKey ${API_KEY}` } : {}) },
      body: JSON.stringify({ pointer: { type: "vesselCapability", shape } }), signal: AbortSignal.timeout(10000), });
    if (!r.ok) return ad;
    const rows = (((await r.json()) as { content?: { vessels?: Array<{ vesselId?: string; vesselName?: string; protocol?: string }> } }).content?.vessels) ?? [];
    const row = rows.find((v) => v.protocol !== "libp2p") ?? rows[0];
    if (!row?.vesselId) return ad;
    ad.vessel = String(row.vesselName || row.vesselId);
    const v = await fetch(`${DISCOVERY}/vessels/${encodeURIComponent(String(row.vesselId))}`, { signal: AbortSignal.timeout(10000) });
    if (v.ok) { const shapes = ((await v.json()) as { shapes?: unknown }).shapes;
      if (Array.isArray(shapes)) for (const s of shapes) if (typeof s === "string") ad.siblings[s] = described[s] ?? null; }
  } catch { /* unreadable: no live vessel named, so nothing is described from it this tick */ }
  return ad; }
async function fetchResolverSchema(shape: string): Promise<Record<string, unknown> | null> {
  try {
    const r = await fetch(`${DISCOVERY}/resolve`, {
      method: "POST",
      headers: { "Content-Type": "application/json", ...(API_KEY ? { Authorization: `ApiKey ${API_KEY}` } : {}) },
      body: JSON.stringify({ pointer: { type: "resolver_schema", shape } }), signal: AbortSignal.timeout(10000), });
    if (!r.ok) return null;
    const d = (await r.json()) as Record<string, any>;
    const c = (d?.body ?? d?.content ?? d) as Record<string, unknown>;
    return c && c["shape"] === shape && c["known"] === true ? c : null;
  } catch { return null; } }
export async function gatherEvidence(shape: string, ad: WriteAdvertisement): Promise<string> { const parts: string[] = [];
  if (ad.vessel) parts.push(`- produced by vessel ${ad.vessel}`);
  const schema = await fetchResolverSchema(shape);
  if (schema) {
    const fields = Array.isArray(schema["fields"]) ? (schema["fields"] as Array<{ name?: unknown; required?: unknown }>).map((f) => `${String(f?.name ?? "")}${f?.required ? "*" : ""}`).filter((n) => n && n !== "*") : [];
    const answers = Array.isArray(schema["response_fields"]) ? (schema["response_fields"] as unknown[]).map(String) : [];
    const env = typeof schema["envelope"] === "string" && schema["envelope"] ? ` under "${schema["envelope"]}"` : "";
    parts.push(`- contract (resolver_schema): takes ${fields.length ? fields.join(", ") : "no declared fields"}${env}${answers.length ? `; answers ${answers.join(", ")}` : ""}`.slice(0, 300));
  }
  const write = pairedWriteOf(shape, ad.siblings);
  if (write) parts.push(`- a store read: the producer also serves its write ${write}, so this shape reads back what that write keeps`);
  try {
    const esc = shape.replace(/"/g, '\\"');
    const [imps] = await sql(
      `SELECT pointer FROM impulse WHERE shape = "${esc}" ORDER BY created_at DESC LIMIT 1;`,
    );
    const p = (imps && imps[0]) ? imps[0].pointer : null;
    if (p) parts.push(`- recent impulse pointer structure: ${JSON.stringify(p).slice(0, 200)}`);
  } catch { /* skip this evidence source */ }
  return parts.join("\n"); }
export async function generateDescription(shape: string, evidence: string, verb: "produces" | "reads" = "produces"): Promise<string | null> {
  const prompt =
    `You are cataloguing a software substrate's data resolvers so an automated planner ` +
    `can match goals to them. Write a SINGLE concise line (one sentence, <200 chars) ` +
    `describing the resolver that ${verb === "reads" ? "reads back the stored records of" : "produces"} the shape "${shape}". ` +
    `Format strictly as: "${verb} <what>; use for <which goals>". ` +
    `Be concrete and grounded in the evidence; do not invent capabilities. ` +
    `Output ONLY the line, no preamble, no quotes.\n\n` +
    `Shape id: ${shape}\n` +
    (evidence ? `Evidence (read-only, gathered without invoking the resolver):\n${evidence}\n`
              : `No trace evidence available; infer conservatively from the shape id alone.\n`);
  try {
    const r = await fetch(`${LLM}/resolve`, {
      method: "POST",
      headers: { "Content-Type": "application/json", ...(process.env.METABOB_API_KEY ? { Authorization: `ApiKey ${process.env.METABOB_API_KEY}` } : {}) },
      body: JSON.stringify({ type: "llm_completion", prompt, model: LLM_MODEL, max_tokens: 120 }), signal: AbortSignal.timeout(30000), });
    if (r.status === 401) { console.error("credential refused (401) — key stale? auto-describe: the llm resolver refused the node key; no description written (environment, not a failure)"); return null; }
    if (!r.ok) return null;
    const d = (await r.json()) as { resolved?: boolean; content?: string };
    if (!d.resolved || typeof d.content !== "string") return null;
    let line = d.content.trim().split("\n")[0].trim();
    line = line.replace(/^["'`]+|["'`]+$/g, "").trim();
    if (line.length < 8) return null;
    if (line.length > 240) line = line.slice(0, 240).trim();
    return line;
  } catch { return null; } }
async function describeShape(shape: string, ad: WriteAdvertisement): Promise<{ description: string | null; evidence: string }> { const evidence = await gatherEvidence(shape, ad);
  return { description: await generateDescription(shape, evidence, pairedWriteOf(shape, ad.siblings) ? "reads" : "produces"), evidence }; }
export function olderVersionRows(logText: string, served: Record<string, string>): string[] {
  const latest = new Map<string, { run?: unknown; description?: unknown; describer_version?: unknown }>();
  for (const l of logText.split("\n")) { if (!l.trim()) continue;
    let e: any;
    try { e = JSON.parse(l); } catch { continue; }
    if (typeof e?.shape !== "string") continue;
    if ((e.event === "describe" && e.applied === true) || (e.event === "resweep" && e.outcome === "unchanged")) latest.set(e.shape, e); }
  const rows: string[] = [];
  for (const [shape, e] of latest) { if (typeof e.run !== "string" || !e.run) continue;
    const v = typeof e.describer_version === "number" ? e.describer_version : 1;
    if (v >= DESCRIBER_VERSION) continue;
    if (typeof e.description !== "string" || served[shape] !== e.description.trim()) continue;
    if (shouldSkip(shape)) continue;
    rows.push(shape); }
  const isWrite = (s: string) => effectOf(s) !== null;
  return [...rows.filter((s) => !isWrite(s)).sort(), ...rows.filter(isWrite).sort()]; }
async function postLearnedDescription(shape: string, description: string, source: string): Promise<boolean> {
  try {
    const r = await fetch(`${DISCOVERY}/registry/shape-descriptions`, {
      method: "POST", headers: {
        "Content-Type": "application/json",
        ...(API_KEY ? { Authorization: `ApiKey ${API_KEY}` } : {}),
      }, body: JSON.stringify({ shape, description, source }), signal: AbortSignal.timeout(10000), });
    return r.ok;
  } catch { return false; } }
export async function main(metricsDir: string = METRICS_DIR): Promise<void> {
  if (!ENABLED) {
    console.log("[auto-describe] AUTO_DESCRIBE_RESOLVERS != 1 — no-op exit");
    return; }
  LOG = `${metricsDir}/auto-describe.jsonl`;
  CURSOR = `${metricsDir}/auto-describe-cursor.json`;
  try {
    await Bun.write(`${metricsDir}/.keep`, "").catch(() => {});
  } catch { /* ignore */ }
  const run = new Date().toISOString();
  const source = `auto-describe-resolvers@${run}`;
  const advertised = await fetchAdvertisedShapes();
  const descriptions = await fetchDescriptions();
  if (descriptions === null) {
    console.log("[auto-describe] shape descriptions unreadable — nothing described this tick");
    return; }
  const described = new Set(Object.keys(descriptions));
  let logText = "";
  try { if (await Bun.file(LOG).exists()) logText = await Bun.file(LOG).text(); } catch { /* no log: nothing to heal */ }
  let resweeps = 0;
  for (const shape of olderVersionRows(logText, descriptions).slice(0, SWEEP_PER_RUN)) {
    try { const ad = await fetchAdvertisement(shape, descriptions);
      if (!ad.vessel) {
        await appendLog({ event: "resweep", run, shape, applied: false, reason: "no_live_vessel" });
        continue; }
      const write = effectOf(shape) !== null;
      const got = write ? { description: deriveWriteDescription(shape, ad), evidence: "" } : await describeShape(shape, ad);
      if (!got.description) {
        await appendLog({ event: "resweep", run, shape, applied: false, reason: write ? "not_derivable" : "llm_no_output" });
        continue; }
      const before = descriptions[shape];
      if (got.description === before) {
        await appendLog({ event: "resweep", run, shape, outcome: "unchanged", description: before, before, after: got.description, describer_version: DESCRIBER_VERSION });
        continue; }
      const ok = await postLearnedDescription(shape, got.description, source);
      if (ok) { resweeps++; descriptions[shape] = got.description; }
      await appendLog({ event: "describe", run, shape, description: got.description, applied: ok, describer_version: DESCRIBER_VERSION, resweep: true, before, after: got.description,
        ...(write ? { derived_from: "advertisement" } : { evidence_chars: got.evidence.length }) });
      console.log(`[auto-describe] ${shape}: ${ok ? "RE-DERIVED" : "post-failed"} (older describer version) :: ${got.description}`);
    } catch (e) { await appendLog({ event: "resweep", run, shape, applied: false, reason: String(e) }); } }
  const gap = advertised.filter((s) => !described.has(s)).filter((s) => !shouldSkip(s));
  const writes = gap.filter((s) => effectOf(s) !== null).sort();
  let derived = 0;
  for (const shape of writes) {
    try { const description = deriveWriteDescription(shape, await fetchAdvertisement(shape, descriptions));
      if (!description) {
        await appendLog({ event: "describe", run, shape, description: null, applied: false, reason: "no_live_vessel" });
        continue; }
      const ok = await postLearnedDescription(shape, description, source);
      if (ok) derived++;
      await appendLog({ event: "describe", run, shape, description, applied: ok, describer_version: DESCRIBER_VERSION, derived_from: "advertisement" });
      console.log(`[auto-describe] ${shape}: ${ok ? "APPLIED" : "post-failed"} (derived) :: ${description}`);
    } catch (e) { await appendLog({ event: "describe", run, shape, description: null, applied: false, reason: String(e) }); } }
  const undescribed = gap.filter((s) => effectOf(s) === null).sort();
  if (undescribed.length === 0) {
    console.log(`[auto-describe] no undescribed data shapes (advertised=${advertised.length}, described=${described.size}, writes derived=${derived}/${writes.length})`);
    await appendLog({ event: "tick_noop", run, advertised: advertised.length, described: described.size, gap: 0, writes: writes.length, derived, resweeps });
    return; }
  const cursor = await readCursor();
  const start = undescribed.length > 0 ? ((cursor.index % undescribed.length) + undescribed.length) % undescribed.length : 0;
  const batch: string[] = [];
  for (let i = 0; i < Math.min(MAX_PER_TICK, undescribed.length); i++) { batch.push(undescribed[(start + i) % undescribed.length]); }
  await writeCursor({ index: (start + batch.length) % Math.max(undescribed.length, 1) });
  let applied = 0;
  for (const shape of batch) {
    try { const ad = await fetchAdvertisement(shape, descriptions);
      if (!ad.vessel) {
        await appendLog({ event: "describe", run, shape, description: null, applied: false, reason: "no_live_vessel" });
        continue; }
      const { description, evidence } = await describeShape(shape, ad);
      if (!description) {
        await appendLog({ event: "describe", shape, description: null, applied: false, reason: "llm_no_output" });
        console.log(`[auto-describe] ${shape}: LLM produced no line — skipped`);
        continue; }
      const ok = await postLearnedDescription(shape, description, source);
      if (ok) applied++;
      await appendLog({ event: "describe", run, shape, description, applied: ok, describer_version: DESCRIBER_VERSION, evidence_chars: evidence.length });
      console.log(`[auto-describe] ${shape}: ${ok ? "APPLIED" : "post-failed"} :: ${description}`);
    } catch (e) { await appendLog({ event: "describe", shape, description: null, applied: false, reason: String(e) }); } }
  console.log(
    `[auto-describe] tick done: gap=${undescribed.length} batch=${batch.length} applied=${applied} writes derived=${derived}/${writes.length} resweeps=${resweeps} ` +
    `(advertised=${advertised.length}, described=${described.size})`,
  );
  await appendLog({ event: "tick_done", run, gap: undescribed.length, batch: batch.length, applied, writes: writes.length, derived, resweeps, advertised: advertised.length, described: described.size });
}
if (import.meta.main) main().catch((e) => { console.error("[auto-describe] fatal (suppressed):", e); });
