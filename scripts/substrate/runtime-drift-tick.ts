#!/usr/bin/env bun
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative } from "node:path";
const RUNTIME_ROOT = process.env.RUNTIME_DRIFT_RUNTIME_ROOT ?? "/vessels";
const CLONE_ROOT = process.env.RUNTIME_DRIFT_CLONE_ROOT ?? "/workspace/git/vessels";
const SUPER_REPO_ROOT = process.env.RUNTIME_DRIFT_SUPER_REPO_ROOT ?? "/workspace/git/super-repo";
const SLOT_DIR =
  process.env.RUNTIME_DRIFT_SLOT_DIR ?? process.env.COMPOSE_SLOT_DIR ??
  `${process.env.WORKSPACE_ROOT ?? "/workspace/git/super-repo"}/compose-slots`;
const REPAIR_ENABLED = process.env.RUNTIME_DRIFT_REPAIR === "1";
const DEV_VESSEL = process.env.DEV_VESSEL_ENDPOINT ?? "http://127.0.0.1:8090";
const KEY = process.env.METABOB_API_KEY ?? "";
type Drift = { vessel: string; files: string[]; runtimeOnly: string[]; cloneOnly: string[] };
function walk(dir: string, base = dir): string[] { if (!existsSync(dir)) return [];
  const out: string[] = [];
  for (const e of readdirSync(dir, { withFileTypes: true })) { const p = join(dir, e.name);
    if (e.isDirectory()) out.push(...walk(p, base));
    else if (e.isFile()) out.push(relative(base, p)); }
  return out; }
function sameBytes(a: string, b: string): boolean {
  try { if (statSync(a).size !== statSync(b).size) return false;
    return readFileSync(a).equals(readFileSync(b));
  } catch { return false; } }
export function compareTrees(cloneSrc: string, runtimeSrc: string): Omit<Drift, "vessel"> { const cloneFiles = new Set(walk(cloneSrc));
  const runtimeFiles = new Set(walk(runtimeSrc));
  const files: string[] = [];
  const runtimeOnly: string[] = [];
  const cloneOnly: string[] = [];
  for (const f of cloneFiles) { if (!runtimeFiles.has(f)) cloneOnly.push(f);
    else if (!sameBytes(join(cloneSrc, f), join(runtimeSrc, f))) files.push(f); }
  for (const f of runtimeFiles) if (!cloneFiles.has(f)) runtimeOnly.push(f);
  return { files: files.sort(), runtimeOnly: runtimeOnly.sort(), cloneOnly: cloneOnly.sort() }; }
const SLOT_STALE_MS = Number(process.env.COMPOSE_SLOT_STALE_MS ?? 20 * 60_000);
export function composeSlotHeld(slotDir: string, now = Date.now()): boolean { if (!existsSync(slotDir)) return false;
  let names: string[];
  try {
    names = readdirSync(slotDir).filter((n) => !n.startsWith("."));
  } catch { return false; }
  for (const n of names) { const p = join(slotDir, n);
    try { if (now - statSync(p).mtimeMs > SLOT_STALE_MS) continue;
      const pid = Number((JSON.parse(readFileSync(p, "utf8")) as { pid?: unknown }).pid);
      if (!Number.isInteger(pid) || pid <= 0) return true;
      try {
        process.kill(pid, 0);
        return true;
      } catch { continue; }
    } catch { return true; } }
  return false; }
async function sh(args: string[], cwd?: string): Promise<{ ok: boolean; out: string }> {
  try { const p = Bun.spawn(args, { cwd, stdout: "pipe", stderr: "pipe" });
    const [out, err] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text()]);
    const code = await p.exited;
    return { ok: code === 0, out: (out + err).trim() };
  } catch (e) { return { ok: false, out: e instanceof Error ? e.message : String(e) }; } }
async function cloneCleanliness(cloneDir: string): Promise<{ clean: boolean; why: string }> { const r = await sh(["git", "-C", cloneDir, "status", "--porcelain"]);
  if (!r.ok) return { clean: false, why: `git could not report status for the clone (${r.out.slice(0, 120)})` };
  if (r.out.length > 0) { const n = r.out.split("\n").length;
    return { clean: false, why: `the clone has ${n} uncommitted change(s), so the commit is not authoritative` };
  }
  return { clean: true, why: "" }; }
function syntacticallyBroken(path: string): boolean { if (!/\.(ts|tsx|js|jsx|mjs|cjs)$/.test(path)) return false;
  try { const src = readFileSync(path, "utf8");
    new Bun.Transpiler({ loader: path.endsWith("x") ? "tsx" : "ts" }).transformSync(src);
    return false;
  } catch { return true; } }
async function emitUncoveredGap(vessel: string) { const runtimeSrc = join(RUNTIME_ROOT, vessel, "src");
  let files: string[] = [];
  try {
    files = readdirSync(runtimeSrc, { recursive: true } as { recursive: true }).map(String).filter((f) => /\.(ts|tsx|js|jsx|mjs|cjs)$/.test(f));
  } catch { }
  const broken = files.filter((f) => syntacticallyBroken(join(runtimeSrc, f)));
  const candidate = join(SUPER_REPO_ROOT, "repos", vessel, "src");
  const hasCandidate = existsSync(candidate);
  const id = `runtime-drift-uncovered-${vessel.replace(/[^a-zA-Z0-9]+/g, "-")}`;
  const summary =
    `${vessel} has a live src tree at ${runtimeSrc} and NO clone under ${CLONE_ROOT}, so it is ` +
    `outside the authority this tick, the self-recovery revert rung, and the sound-close oracle all ` +
    `read from — it can be neither verified nor repaired nor closed against by any of them. ` +
    (broken.length
      ? `${broken.length} of its ${files.length} live source file(s) DO NOT PARSE (${broken.slice(0, 4).join(", ")}). ` +
        `The unit may report healthy right now because the module is already in memory; it will FAIL TO LOAD on its next ` +
        `restart, and self-recovery restarts vessels routinely. Treat a green /health here as a statement about the last load. `
      : `Its ${files.length} live source file(s) parse, so this is a coverage gap rather than an imminent outage. `) +
    (hasCandidate
      ? `A candidate authority EXISTS at ${candidate} — an in-container git working tree, which no prescription forbids as a ` +
        `recovery source. Deciding whether it is authoritative (or whether this vessel must be given a clone under ${CLONE_ROOT} ` +
        `plus a last-good pin) is the fix; the three mechanisms above should then share that definition rather than each hardcoding one. `
      : `No candidate authority was found at ${candidate}, so this vessel currently has NO committed source anywhere this tick can see. `);
  try {
    await fetch(`${DEV_VESSEL}/v2/impulses/resolve`, {
      method: "POST",
      headers: { "Content-Type": "application/json", ...(KEY ? { Authorization: `ApiKey ${KEY}` } : {}) },
      body: JSON.stringify({
        impulse: {
          type: "substrateGap_write", gap: {
            id, category: "systematic_failure", source: "substrate_detected", summary, detected_at: new Date().toISOString(), status: "open", classification_metadata: {
              edit_site: "scripts/substrate/runtime-drift-tick.ts",
              expected_literal: `existsSync(join(CLONE_ROOT, v, "src"))`,
              falsifier_note:
                `POLARITY: the literal must go ABSENT or be joined by a second authority. While the covered set is ` +
                `defined solely as CLONE_ROOT, ${vessel} stays outside every mechanism that reads that definition.`,
              uncovered_vessel: vessel, live_parses: broken.length === 0, broken_files: broken.slice(0, 8), candidate_authority: hasCandidate ? candidate : null, }, }, }, }), });
  } catch { } }
async function emitGap(vessel: string, d: Omit<Drift, "vessel">, broken: string[], repaired: boolean, why: string) {
  const id = `runtime-drift-${vessel.replace(/[^a-zA-Z0-9]+/g, "-")}`;
  const summary =
    `The live runtime tree of ${vessel} diverges from its committed source. ` +
    `${d.files.length} file(s) differ` +
    (d.runtimeOnly.length ? `, ${d.runtimeOnly.length} exist only in the runtime tree` : "") +
    (d.cloneOnly.length ? `, ${d.cloneOnly.length} exist only in the clone` : "") +
    `: ${[...d.files, ...d.runtimeOnly].slice(0, 8).join(", ")}. ` +
    (broken.length
      ? `${broken.length} of them do NOT PARSE (${broken.slice(0, 4).join(", ")}), so the unit will fail to load them on its next restart even though it is healthy now — the module is already in memory. `
      : `They parse, so this is an un-reverted edit rather than imminent breakage. `) +
    (repaired
      ? `REPAIRED: mirror-to-live restored the runtime tree from the committed source. `
      : `NOT repaired (${why}). `) +
    `/vessels is a mirror of committed source; divergence with no compose holding a slot means an edit was applied and never rolled back.`;
  try {
    await fetch(`${DEV_VESSEL}/v2/impulses/resolve`, {
      method: "POST",
      headers: { "Content-Type": "application/json", ...(KEY ? { Authorization: `ApiKey ${KEY}` } : {}) },
      body: JSON.stringify({
        impulse: {
          type: "substrateGap_write", gap: {
            id, category: "systematic_failure", source: "substrate_detected", summary, detected_at: new Date().toISOString(), status: "open", }, }, }), });
  } catch { } }
async function main() {
  if (!existsSync(RUNTIME_ROOT) || !existsSync(CLONE_ROOT)) {
    console.log(`[runtime-drift] roots absent (runtime=${RUNTIME_ROOT} clone=${CLONE_ROOT}) — nothing to check`);
    return; }
  const slotHeld = composeSlotHeld(SLOT_DIR);
  const runtimeDirs = readdirSync(RUNTIME_ROOT, { withFileTypes: true }).filter((e) => e.isDirectory()).map((e) => e.name).filter(
      (v) => existsSync(join(RUNTIME_ROOT, v, "src")) && !v.includes("-mitosis-") && v !== "vessel-id-placeholder", );
  const vessels = runtimeDirs.filter((v) => existsSync(join(CLONE_ROOT, v, "src")));
  const unmonitored = runtimeDirs.filter((v) => !existsSync(join(CLONE_ROOT, v, "src")));
  if (unmonitored.length > 0) {
    console.warn(
      `[runtime-drift] NOT COVERED (${unmonitored.length}): ${unmonitored.join(", ")} — ` +
        `a live src tree with no clone under ${CLONE_ROOT} cannot be verified or repaired by this tick`,
    );
    for (const v of unmonitored) await emitUncoveredGap(v); }
  if (vessels.length === 0) {
    console.warn(`[runtime-drift] CHECKED NOTHING: no vessel has both ${CLONE_ROOT}/<v>/src and ${RUNTIME_ROOT}/<v>/src`);
    return; }
  let drifted = 0;
  for (const v of vessels) { const cloneSrc = join(CLONE_ROOT, v, "src");
    const runtimeSrc = join(RUNTIME_ROOT, v, "src");
    const d = compareTrees(cloneSrc, runtimeSrc);
    if (d.files.length === 0 && d.runtimeOnly.length === 0 && d.cloneOnly.length === 0) continue;
    drifted += 1;
    const broken = [...d.files, ...d.runtimeOnly].filter((f) => syntacticallyBroken(join(runtimeSrc, f)));
    let repaired = false;
    let why = "";
    if (!REPAIR_ENABLED) {
      why = "repair not armed (pull-sync owns mirroring; set RUNTIME_DRIFT_REPAIR=1 to arm)";
    } else if (slotHeld) {
      why = "a compose holds a slot — in-place edits are expected right now";
    } else { const clone = await cloneCleanliness(join(CLONE_ROOT, v));
      if (!clone.clean) {
        why = clone.why;
      } else { const head = await sh(["git", "-C", join(CLONE_ROOT, v), "rev-parse", "HEAD"]);
        const r = head.ok
          ? await sh(["mirror-to-live", v, CLONE_ROOT, head.out.trim()])
          : { ok: false, out: `could not read clone HEAD: ${head.out.slice(0, 120)}` };
        repaired = r.ok;
        if (!repaired) why = `mirror-to-live failed: ${r.out.slice(0, 200)}`;
      } }
    console.warn(
      `[runtime-drift] ${v}: ${d.files.length} differ, ${d.runtimeOnly.length} runtime-only, ` +
        `${d.cloneOnly.length} clone-only, ${broken.length} DO NOT PARSE` +
        (repaired ? " — REPAIRED via mirror-to-live" : ` — not repaired (${why})`) +
        ` :: ${[...d.files, ...d.runtimeOnly].slice(0, 6).join(", ")}`,
    );
    await emitGap(v, d, broken, repaired, why); }
  if (drifted === 0) {
    console.log(
      `[runtime-drift] ${vessels.length} vessels checked, runtime matches committed source` +
        (unmonitored.length > 0 ? ` (${unmonitored.length} not coverable — see above)` : ""),
    ); } }
if (import.meta.main) await main();
