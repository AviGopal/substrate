const NS = process.env.SURREALDB_NAMESPACE || "activity-system";
const DB = process.env.SURREALDB_DATABASE || "learning_loop";
const PASS = process.env.SURREALDB_PASSWORD || process.env.SURREAL_PASS || "";
const USER = process.env.SURREALDB_USERNAME || "root";
const SQL_URL = (process.env.SURREALDB_URL || "http://127.0.0.1:8000").replace(/\/$/, "") + "/sql";
const DEV = process.env.DEV_VESSEL_ENDPOINT || process.env.DEVELOPMENT_VESSEL_URL || "http://127.0.0.1:8090";
const KEY = process.env.METABOB_API_KEY ?? "";
const sqlAuth = "Basic " + Buffer.from(`${USER}:${PASS}`).toString("base64");
const HISTORY_DAYS = 10;
const MIN_DAY_SAMPLES = 40;
const MIN_BASELINE_DAYS = 3;
const DEGRADED_MULTIPLE = 1.6;
const MIN_ABSOLUTE_MARGIN = 0.08;
const MIN_Z = 2.5;
async function sql(q: string): Promise<unknown[]> {
  const resp = await fetch(SQL_URL, {
    method: "POST", headers: {
      Authorization: sqlAuth, "surreal-ns": NS, "surreal-db": DB, Accept: "application/json", "Content-Type": "text/plain", }, body: q, });
  if (!resp.ok) throw new Error(`sql ${resp.status}`);
  return (await resp.json()) as unknown[]; }
function rowsOf(res: unknown[], i: number): Record<string, unknown>[] { const r = (res[i] as { result?: unknown } | undefined)?.result;
  return Array.isArray(r) ? (r as Record<string, unknown>[]) : []; }
function median(xs: number[]): number { if (xs.length === 0) return 0;
  const s = [...xs].sort((a, b) => a - b);
  const m = s.length >> 1;
  return s.length % 2 ? s[m]! : (s[m - 1]! + s[m]!) / 2; }
function zScore(hits: number, n: number, p0: number): number { if (n === 0 || p0 <= 0 || p0 >= 1) return 0;
  const se = Math.sqrt((p0 * (1 - p0)) / n);
  return se > 0 ? (hits / n - p0) / se : 0; }
async function emitGap(id: string, summary: string, meta: Record<string, unknown>): Promise<void> {
  const r = await fetch(`${DEV}/v2/impulses/resolve`, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...(KEY ? { Authorization: `ApiKey ${KEY}` } : {}) },
    body: JSON.stringify({ impulse: { type: "substrateGap_write", gap: { id, status: "open", category: "instrumentation_gap", source: "substrate_detected", summary, classification_metadata: meta } } }),
  }).catch((e) => { console.error(`[compose-drift] emitGap ${id} failed:`, e); return null; });
  if (r && !r.ok) console.error(`[compose-drift] emitGap ${id} HTTP ${r.status}`);
}
type Day = { day: string; n: number; hard: number; rate: number };
async function main(): Promise<void> { const since = new Date(Date.now() - HISTORY_DAYS * 86400_000).toISOString();
  const res = await sql(
    `SELECT executed_at, metadata FROM execution ` +
      `WHERE activity_id CONTAINS 'feature_compose' AND executed_at > d'${since}';\n`,
  );
  const rows = rowsOf(res, 0);
  const byDay = new Map<string, { n: number; hard: number }>();
  for (const row of rows) { const ts = String(row["executed_at"] ?? "");
    const day = ts.slice(0, 10);
    if (day.length !== 10) continue;
    const meta = (row["metadata"] ?? {}) as Record<string, unknown>;
    const bucket = byDay.get(day) ?? { n: 0, hard: 0 };
    bucket.n++;
    if (meta["apply_failed"] === true && Number(meta["ops_applied"] ?? -1) === 0) bucket.hard++;
    byDay.set(day, bucket); }
  const today = new Date().toISOString().slice(0, 10);
  const days: Day[] = [...byDay.entries()].map(([day, b]) => ({ day, n: b.n, hard: b.hard, rate: b.n > 0 ? b.hard / b.n : 0 })).sort((a, b) => a.day.localeCompare(b.day));
  const complete = days.filter((d) => d.day !== today && d.n >= MIN_DAY_SAMPLES);
  if (complete.length < MIN_BASELINE_DAYS + 1) { const volume = rows.length;
    if (volume >= MIN_DAY_SAMPLES * (MIN_BASELINE_DAYS + 1)) {
      await emitGap("compose-drift-detector-checked-nothing",
        `compose-drift-tick saw ${volume} feature_compose execution(s) in the last ${HISTORY_DAYS} days but could evaluate only ${complete.length} complete day(s) with at least ${MIN_DAY_SAMPLES} samples, which is fewer than the ${MIN_BASELINE_DAYS + 1} needed to assert a baseline. ` +
          `A detector that checks nothing is indistinguishable from a detector that finds nothing, which is the class this detector exists to catch. ` +
          `Either execution rows stopped carrying the metadata this instrument reads (apply_failed / ops_applied), or the activity id for composition changed and 'feature_compose' no longer matches it.`,
        { detector: "compose-drift-tick", evaluated_days: complete.length, rows: volume, falsifier: "class2", evidence_resolve: { shape: "activityExecutionTrace" } }, );
      console.log(`[compose-drift] META-GAP: ${volume} rows, only ${complete.length} evaluable day(s)`);
      return; }
    console.log(`[compose-drift] insufficient history — ${complete.length} complete day(s), ${volume} row(s); abstaining`);
    return; }
  const latest = complete[complete.length - 1]!;
  const baselineDays = complete.slice(0, -1).slice(-HISTORY_DAYS);
  const baseRate = median(baselineDays.map((d) => d.rate));
  const baseN = baselineDays.reduce((s, d) => s + d.n, 0);
  const baseHard = baselineDays.reduce((s, d) => s + d.hard, 0);
  const z = zScore(latest.hard, latest.n, baseRate);
  const degraded =
    latest.rate >= baseRate * DEGRADED_MULTIPLE && latest.rate - baseRate >= MIN_ABSOLUTE_MARGIN && z >= MIN_Z;
  const series = complete
    .map((d) => `  ${d.day}  n=${String(d.n).padStart(4)}  hard=${String(d.hard).padStart(4)}  ${(d.rate * 100).toFixed(1)}%`)
    .join("\n");
  if (!degraded) {
    console.log(
      `[compose-drift] OK — ${latest.day} ${(latest.rate * 100).toFixed(1)}% vs self-baseline ${(baseRate * 100).toFixed(1)}% ` +
        `(median of ${baselineDays.length} day(s), z=${z.toFixed(2)}) over ${complete.length} evaluable day(s)`,
    );
    return; }
  await emitGap("compose-anchor-failure-rate-degraded",
    `The composer's hard anchor-failure rate on ${latest.day} was ${(latest.rate * 100).toFixed(1)}% (${latest.hard}/${latest.n}), against a self-derived baseline of ${(baseRate * 100).toFixed(1)}% — the MEDIAN of its own preceding ${baselineDays.length} complete days, which together carried ${baseHard}/${baseN} (one-sample z=${z.toFixed(2)} against that median). The median is used rather than the pooled rate so that a previously degraded day cannot raise the bar this check is later judged against.\n\n` +
      `INSTRUMENT: population = executions whose activity_id contains 'feature_compose'; numerator = metadata.apply_failed === true AND metadata.ops_applied === 0, i.e. a hard anchor failure where NOTHING was applied. The looser predicate apply_failed alone reports a materially higher number and is a different metric; do not compare across the two.\n\n` +
      `PER-DAY SERIES (complete days only; today is excluded as partial):\n${series}\n\n` +
      `WHY THIS MATTERS AND WHY IT RECURS: feature-compose.ts is the component that performs every code change in this substrate, including changes to itself, and it has no test file. Its own pipeline logs the condition on every run: "every gate below this point READS the diff; only a test RUNS it. A FAVORABLE verdict here means the change was reviewed, never executed." A regression in this component therefore degrades the capability needed to detect and repair it. The precedent is f0cfb91 — a one-line inverted boolean that disabled the blind-edit anchor repair for two days while passing typecheck, the semantic gate and mitosis cutover.\n\n` +
      `FIRST DIAGNOSTIC STEP: list autonomous commits to the composer inside the degraded window and inspect them as a set, not individually — 'git log --author="Substrate Autonomous" --since=<day> -- src/resolvers/feature-compose.ts'. A single-line boolean inversion is the established shape of this failure and will not stand out in any one diff.`,
    {
      detector: "compose-drift-tick", day: latest.day, rate: latest.rate, baseline_rate: baseRate,
      baseline_days: baselineDays.length, z, samples: latest.n, edit_site: "repos/development-vessel/src/resolvers/feature-compose.ts",
      falsifier: "class2", evidence_resolve: { shape: "activityExecutionTrace" }, measurement:
        "per-day: hard anchor-failure rate (apply_failed AND ops_applied==0) over feature_compose executions exceeds max(1.6x, +8pp) of the median of the composer's own preceding complete days, with two-proportion z >= 2.5; partial days excluded; days below 40 samples excluded",
    }, );
  console.log(
    `[compose-drift] DEGRADED ${latest.day}: ${(latest.rate * 100).toFixed(1)}% vs baseline ${(baseRate * 100).toFixed(1)}% (z=${z.toFixed(2)}, n=${latest.n})`,
  ); }
main().catch((e) => {
  console.error("[compose-drift] failed:", e instanceof Error ? e.message : String(e));
  process.exit(1); });
