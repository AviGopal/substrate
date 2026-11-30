// ingest-docs-as-concepts — upsert active doc sections into concept-db and reap stale ones.
// Excludes archived and Gen-1 workflow docs so concept retrieval reflects the A1-A5 architecture.
import { readFile, readdir, stat } from "node:fs/promises";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { createHash } from "node:crypto";

const ROOT = (process.env["INGEST_DOCS_ROOT"] ?? process.env["SUBSTRATE_ROOT"] ?? process.cwd()).replace(/\/$/, "");
const CONCEPT_DB = (process.env["CONCEPT_DB_ENDPOINT"] || "http://127.0.0.1:8260").replace(/\/$/, "");
const API_KEY = process.env["METABOB_API_KEY"] ?? "";
const MANIFEST_PATH = process.env["INGEST_MANIFEST"] ?? "/workspace/.docs-ingest-manifest.json";
const DRYRUN = process.env["INGEST_DRYRUN"] === "1";
const DEV_VESSEL = (process.env["DEV_VESSEL_ENDPOINT"] || process.env["DEVELOPMENT_VESSEL_URL"] || "").replace(/\/$/, "");
const MIN_SECTION_CHARS = 200;
const MAX_CONTENT_CHARS = 2400;
const REAP_MAX_FRACTION = 0.85;
const PACE_MS = Number(process.env["INGEST_PACE_MS"] ?? "25");
const MAX_ATTEMPTS = Number(process.env["INGEST_MAX_ATTEMPTS"] ?? "3");
const REAP_GAP_ID = "docs-reap-refused";

// Stale Gen-1 workflow/activity docs excluded from active concept ingestion.
export const EXCLUDED_DOC_PREFIXES = ["docs/archive/", "docs/guides/"] as const;
export const EXCLUDED_GEN1_DOCS = new Set<string>([
  "docs/API_V2_ACTIVITY.md",
  "docs/LIVE_DEVELOPMENT.md",
  "docs/architecture/GOAL_EXECUTION_PATHS_SCHEMA.md",
  "docs/architecture/sequences/04-improvisation-failure-modes.md",
  "docs/architecture/sequences/05-hooks-behavior-injection.md",
  "docs/specs/activity-level-executor-hooks.md",
  "docs/specs/impulse-write-resolver.md",
  "docs/process/LEARNING_LOOP_SELFTEST.md",
  "docs/process/SHAPE_ACTION_EVIDENCE_EXPECTATIONS.md",
  "docs/process/IMPULSE_CONFORMANCE_LEDGER.md",
]);

export function isExcludedDoc(relpath: string): boolean {
  const norm = relpath.replace(/\\/g, "/");
  return EXCLUDED_GEN1_DOCS.has(norm) || EXCLUDED_DOC_PREFIXES.some((p) => norm.startsWith(p));
}

const authHeaders = { "Content-Type": "application/json", ...(API_KEY ? { Authorization: `ApiKey ${API_KEY}` } : {}) };
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

async function fetchRetry(url: string, init: RequestInit): Promise<Response | null> {
  for (let a = 1; a <= MAX_ATTEMPTS; a++) {
    try {
      const res = await fetch(url, init);
      if (res.ok || (res.status < 500 && res.status !== 429)) return res;
    } catch { /* retry */ }
    if (a < MAX_ATTEMPTS) await sleep(250 * a);
  }
  return null;
}

const slug = (s: string) => s.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "").slice(0, 60);
const hash = (s: string) => createHash("sha256").update(s).digest("hex").slice(0, 16);

function sections(md: string): Array<{ heading: string; body: string }> {
  const out: Array<{ heading: string; body: string }> = [];
  for (const part of md.split(/\n(?=#{2,3} )/)) {
    const m = part.match(/^#{2,3}\s+(.+)$/m);
    const heading = m?.[1]?.trim() ?? "(intro)";
    const body = part.replace(/^#{2,3}\s+.+$/m, "").trim();
    if (body.length >= MIN_SECTION_CHARS) out.push({ heading, body: body.slice(0, MAX_CONTENT_CHARS) });
  }
  return out;
}

async function walkMd(dir: string, relBase: string, out: string[]): Promise<void> {
  let entries: string[];
  try { entries = await readdir(dir); } catch { return; }
  for (const e of entries) {
    if (e === "node_modules" || e === ".git" || e === "dist" || e.startsWith(".")) continue;
    if (relBase === "docs" && (e === "archive" || e === "guides")) continue;
    const abs = join(dir, e);
    let isDir = false;
    try { isDir = (await stat(abs)).isDirectory(); } catch { continue; }
    const rel = join(relBase, e);
    if (isDir) await walkMd(abs, rel, out);
    else if (e.endsWith(".md") && !isExcludedDoc(rel)) out.push(rel);
  }
}

export async function watchedDocs(root = ROOT): Promise<string[]> {
  if (process.env["INGEST_DOCS"]) {
    return process.env["INGEST_DOCS"].split(",").map((s) => s.trim()).filter((p) => p && !isExcludedDoc(p));
  }
  const docs: string[] = [];
  await walkMd(join(root, "docs"), "docs", docs);
  if (existsSync(join(root, "CLAUDE.md"))) docs.push("CLAUDE.md");
  const reposRoot = join(root, "repos");
  try {
    for (const v of (await readdir(reposRoot)).sort()) {
      if (v.startsWith(".")) continue;
      for (const name of ["CLAUDE.md", "README.md"]) {
        if (existsSync(join(reposRoot, v, name))) docs.push(`repos/${v}/${name}`);
      }
    }
  } catch { /* no repos dir */ }
  return docs;
}

type Manifest = Record<string, { hash: string; id: string }>;
const loadManifest = (): Manifest => { try { return JSON.parse(readFileSync(MANIFEST_PATH, "utf8")) as Manifest; } catch { return {}; } };
const shapeFor = (relpath: string) => relpath.startsWith("docs/architecture/") ? "architecturePrinciple" : "docSection";

async function createConcept(relpath: string, heading: string, body: string, sectionKey: string): Promise<string | null> {
  try {
    const res = await fetchRetry(`${CONCEPT_DB}/concepts`, {
      method: "POST",
      headers: authHeaders,
      body: JSON.stringify({
        source_type: "doc_expectation",
        content: `${heading}\n\n${body}`,
        shape: shapeFor(relpath),
        summary: `${relpath}: ${heading}`.slice(0, 160),
        pointer: { type: "memo", path: relpath, doc_path: relpath, section: heading, section_key: sectionKey, source: "docs-expectation-ingest" },
      }),
      signal: AbortSignal.timeout(30_000),
    });
    if (!res || !res.ok) return null;
    const c = (await res.json()) as { id?: string };
    return typeof c.id === "string" ? c.id : null;
  } catch { return null; }
}

async function patchConcept(id: string, relpath: string, heading: string, body: string): Promise<boolean> {
  try {
    const res = await fetchRetry(`${CONCEPT_DB}/concepts/${encodeURIComponent(id)}`, {
      method: "PATCH",
      headers: authHeaders,
      body: JSON.stringify({ content: `${heading}\n\n${body}`, summary: `${relpath}: ${heading}`.slice(0, 160) }),
      signal: AbortSignal.timeout(30_000),
    });
    return !!res && res.ok;
  } catch { return false; }
}

async function deleteConcept(id: string): Promise<boolean> {
  try {
    const res = await fetchRetry(`${CONCEPT_DB}/concepts/${encodeURIComponent(id)}`, {
      method: "DELETE",
      headers: authHeaders,
      signal: AbortSignal.timeout(30_000),
    });
    return !!res && (res.ok || res.status === 404);
  } catch { return false; }
}

async function writeGap(gap: Record<string, unknown>): Promise<{ ok: true } | { ok: false; why: string }> {
  if (!DEV_VESSEL) return { ok: false, why: "DEV_VESSEL not configured" };
  try {
    const res = await fetch(`${DEV_VESSEL}/v2/impulses/resolve`, {
      method: "POST",
      headers: authHeaders,
      body: JSON.stringify({ impulse: { type: "substrateGap_write", gap } }),
      signal: AbortSignal.timeout(20_000),
    });
    let body: { success?: unknown; shape?: unknown; error?: unknown; body?: { detail?: unknown; error?: unknown } } = {};
    try { body = await res.json() as typeof body; } catch { /* not JSON */ }
    if (!res.ok || body.success !== true || body.shape === "structuredError") {
      const detail = body.body?.detail ?? body.error ?? body.body?.error ?? "no detail";
      return { ok: false, why: `http=${res.status} success=${String(body.success)} shape=${String(body.shape)}: ${String(detail).slice(0, 300)}` };
    }
    return { ok: true };
  } catch (e) {
    return { ok: false, why: (e as Error).message };
  }
}

async function fileReapRefusedGap(detail: {
  candidates: string[]; limit: number; priorSize: number; docs: number; forced: boolean;
}): Promise<"filed" | "failed" | "unconfigured"> {
  if (!DEV_VESSEL) {
    console.error(`[ingest-docs] reap refused (${detail.candidates.length} > ${detail.limit}); DEV_VESSEL not configured, gap not filed`);
    return "unconfigured";
  }
  const emptyWalk = detail.docs === 0;
  const summary = emptyWalk
    ? `ingest-docs refused its reap: the doc walk found no documents, so ${detail.candidates.length} manifest section(s) could not be verified`
    : `ingest-docs refused to reap ${detail.candidates.length} stale doc section(s): over the safety limit of ${detail.limit} (${REAP_MAX_FRACTION * 100}% of ${detail.priorSize})`;
  const r = await writeGap({
    id: REAP_GAP_ID,
    category: "documentation_drift",
    source: "substrate_detected",
    status: "open",
    detected_at: new Date().toISOString(),
    summary,
    classification_metadata: {
      detector: "ingest-docs-as-concepts",
      cause: emptyWalk ? "empty_walk" : "over_limit",
      reap_candidates: detail.candidates.length,
      reap_limit: detail.limit,
      manifest_size: detail.priorSize,
      docs_walked: detail.docs,
      forced: detail.forced,
      sample_candidates: detail.candidates.slice(0, 20),
      root: ROOT,
      manifest: MANIFEST_PATH,
    },
  });
  if (r.ok === false) {
    console.error(`[ingest-docs] reap refused; gap filing FAILED (${r.why})`);
    return "failed";
  }
  return "filed";
}

async function closeReapRefusedGap(reaped: number): Promise<"closed" | "none" | "failed"> {
  if (!DEV_VESSEL) return "none";
  let open: Record<string, unknown> | undefined;
  try {
    const res = await fetch(`${DEV_VESSEL}/v2/impulses/resolve`, {
      method: "POST",
      headers: authHeaders,
      body: JSON.stringify({ impulse: { type: "substrateGap", id: REAP_GAP_ID, limit: 1 } }),
      signal: AbortSignal.timeout(20_000),
    });
    const body = await res.json() as { success?: unknown; body?: { gaps?: Array<Record<string, unknown>> } };
    if (!res.ok || body.success !== true) {
      console.error(`[ingest-docs] could not read gap ${REAP_GAP_ID} (http=${res.status})`);
      return "failed";
    }
    open = (body.body?.gaps ?? []).find((g) => g["id"] === REAP_GAP_ID && g["status"] === "open");
  } catch (e) {
    console.error(`[ingest-docs] could not read gap ${REAP_GAP_ID}: ${(e as Error).message}`);
    return "failed";
  }
  if (!open) return "none";
  const r = await writeGap({
    ...open,
    status: "closed",
    closed_reason: "violation_not_reproduced_on_rescan",
    classification_metadata: {
      ...((open["classification_metadata"] as Record<string, unknown> | undefined) ?? {}),
      closed_by: "ingest-docs-as-concepts",
      close_basis: "condition_gone_on_rescan",
      closed_by_run: { at: new Date().toISOString(), reaped },
    },
  });
  if (r.ok === false) {
    console.error(`[ingest-docs] reap went through but closing gap ${REAP_GAP_ID} FAILED (${r.why})`);
    return "failed";
  }
  return "closed";
}

async function main(): Promise<void> {
  const docs = await watchedDocs();
  const forced = !!process.env["INGEST_DOCS"];
  const manifest = loadManifest();
  const priorSize = Object.keys(manifest).length;
  let created = 0, updated = 0, skipped = 0, failed = 0, scanned = 0;
  const seenKeys = new Set<string>();
  const readOk = new Set<string>();

  for (const relpath of docs) {
    let md: string;
    try { md = await readFile(join(ROOT, relpath), "utf8"); } catch { continue; }
    readOk.add(relpath);
    for (const s of sections(md)) {
      scanned++;
      const sectionKey = `${relpath}#${slug(s.heading)}`;
      seenKeys.add(sectionKey);
      const contentHash = hash(`${s.heading}\n\n${s.body}`);
      const prior = manifest[sectionKey];
      if (prior && prior.hash === contentHash) { skipped++; continue; }
      if (DRYRUN) { prior ? updated++ : created++; continue; }
      if (prior?.id && await patchConcept(prior.id, relpath, s.heading, s.body)) {
        manifest[sectionKey] = { hash: contentHash, id: prior.id };
        updated++;
        continue;
      }
      const id = await createConcept(relpath, s.heading, s.body, sectionKey);
      if (id) { manifest[sectionKey] = { hash: contentHash, id }; created++; }
      else failed++;
      if (PACE_MS > 0) await sleep(PACE_MS);
    }
  }

  const candidates = Object.keys(manifest).filter((key) => {
    if (seenKeys.has(key)) return false;
    const relpath = key.slice(0, key.lastIndexOf("#"));
    if (readOk.has(relpath)) return true;
    if (forced) return false;
    return !docs.includes(relpath);
  });

  const limit = Math.floor(priorSize * REAP_MAX_FRACTION);
  const refused = docs.length === 0 || candidates.length > limit;
  let reaped = 0, reapFailed = 0;
  if (!refused && !DRYRUN) {
    for (const key of candidates) {
      const entry = manifest[key];
      if (entry?.id && await deleteConcept(entry.id)) { delete manifest[key]; reaped++; }
      else reapFailed++;
      if (PACE_MS > 0) await sleep(PACE_MS);
    }
  }

  if (!DRYRUN) { try { await Bun.write(MANIFEST_PATH, JSON.stringify(manifest, null, 0)); } catch { /* best-effort */ } }

  const nothingToVerify = candidates.length === 0 && priorSize === 0;
  const reapGap = DRYRUN ? null : refused
    ? (nothingToVerify ? "not_filed_nothing_on_record" : await fileReapRefusedGap({ candidates, limit, priorSize, docs: docs.length, forced }))
    : await closeReapRefusedGap(reaped);

  console.log(JSON.stringify({
    ingest: "docs-as-concepts", root: ROOT, docs: docs.length, scanned,
    created, updated, skipped, failed,
    reap: refused ? "refused" : DRYRUN ? "dryrun" : "ok",
    reapCandidates: candidates.length, reapLimit: limit, reaped, reapFailed,
    reapGap, manifest: MANIFEST_PATH, dryrun: DRYRUN,
  }, null, 2));
}

if (import.meta.main) {
  main().catch((e) => { console.error("[ingest-docs] fatal", e); process.exit(1); });
}
