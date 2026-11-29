#!/usr/bin/env bun
const PASS = (await Bun.file("/etc/substrate/env").text()).match(/SURREAL_PASS="?([^"\s]+)"?/)?.[1] ?? "";
const q = async (sql: string): Promise<any[]> => (await (await fetch("http://127.0.0.1:8000/sql", {
    method: "POST",
    headers: { "Content-Type": "text/plain", Accept: "application/json", "surreal-ns": "activity-system", "surreal-db": "learning_loop", Authorization: "Basic " + btoa("root:" + PASS) },
    body: sql, })).json());
const rows = (await q("SELECT parent_activity_id, child_activity_id, execution_count, edge_kind, genuine FROM activity_composition_graph;"))[0]?.result ?? [];
const RHO_WINDOW_HOURS = 6;
async function countOrNull(sql: string): Promise<number | null> {
  try { const res = (await q(sql))[0];
    if (!res || res.status !== "OK") return null;
    const r = res.result;
    if (!Array.isArray(r)) return null;
    if (r.length === 0) return 0;
    const c = r[0]?.count;
    return typeof c === "number" ? c : null;
  } catch { return null; } }
const vpmTotal = await countOrNull("SELECT count() FROM variant_performance_metrics GROUP ALL;");
const vpmRecent = await countOrNull(
  `SELECT count() FROM variant_performance_metrics WHERE created_at > time::now() - ${RHO_WINDOW_HOURS}h GROUP ALL;`,
);
const vpmUninformed = await countOrNull("SELECT count() FROM variant_performance_metrics WHERE thompson_alpha <= 1.05 AND thompson_beta <= 1.05 GROUP ALL;", );
const rhoMintsPerHour =
  vpmRecent === null ? null : Math.round((vpmRecent / RHO_WINDOW_HOURS) * 1e4) / 1e4;
const rhoGrow =
  vpmRecent === null || vpmTotal === null || vpmTotal === 0
    ? null
    : Math.round((vpmRecent / RHO_WINDOW_HOURS / vpmTotal) * 1e6) / 1e6;
const HOOKS = ["validator-dispatch", "slot-binding"];
const touchesHook = (s: string) => HOOKS.some((h) => (s || "").includes(h));
const isGenuineEdge = (r: any): boolean => { if (r && typeof r.genuine === "boolean") return r.genuine;
  if (r && typeof r.edge_kind === "string" && r.edge_kind.length > 0) return r.edge_kind === "genuine";
  return !touchesHook(r.parent_activity_id) && !touchesHook(r.child_activity_id); };
function analyze(rowsIn: any[]) { const idx = new Map<string, number>();
  const id = (s: string): number => { if (!idx.has(s)) idx.set(s, idx.size); return idx.get(s)!; };
  const E: Array<[number, number, number]> = [];
  for (const r of rowsIn) { if (!r.parent_activity_id || !r.child_activity_id) continue;
    if (r.parent_activity_id === r.child_activity_id) continue;
    E.push([id(r.parent_activity_id), id(r.child_activity_id), Math.max(1, Number(r.execution_count) || 1)]); }
  const n = idx.size;
  const A: number[][] = Array.from({ length: n }, () => new Array(n).fill(0));
  for (const [u, v, w] of E) { A[u][v] += w; A[v][u] += w; }
  const deg = A.map((row) => row.reduce((a, b) => a + b, 0));
  const comp = new Array(n).fill(-1);
  let nc = 0;
  for (let s = 0; s < n; s++) { if (comp[s] !== -1) continue;
    nc++; const stack = [s]; comp[s] = nc;
    while (stack.length) { const u = stack.pop()!; for (let v = 0; v < n; v++) if (A[u][v] > 0 && comp[v] === -1) { comp[v] = nc; stack.push(v); } } }
  const compSizes: Record<number, number> = {};
  for (const c of comp) compSizes[c] = (compSizes[c] ?? 0) + 1;
  const largest = Math.max(0, ...Object.values(compSizes));
  const gcId = Number(Object.entries(compSizes).sort((a, b) => b[1] - a[1])[0]?.[0] ?? -1);
  const gc: number[] = [];
  for (let i = 0; i < n; i++) if (comp[i] === gcId) gc.push(i);
  function fiedler(sub: number[]): number { const m = sub.length;
    if (m < 2) return 0;
    const pos = new Map<number, number>(); sub.forEach((g, i) => pos.set(g, i));
    const subDeg = sub.map((g) => sub.reduce((a, h) => a + (A[g][h] || 0), 0));
    const dsqrt = subDeg.map((d) => (d > 0 ? Math.sqrt(d) : 0));
    const w0 = dsqrt.slice();
    const w0n = Math.hypot(...w0); for (let i = 0; i < m; i++) w0[i] /= (w0n || 1);
    const c = 2;
    const mul = (x: number[]): number[] => { const y = new Array(m).fill(0);
      for (let ui = 0; ui < m; ui++) { let acc = 0; const du = dsqrt[ui] || 1;
        const u = sub[ui];
        for (let vi = 0; vi < m; vi++) { const v = sub[vi]; if (A[u][v]) acc += (A[u][v] / (du * (dsqrt[vi] || 1))) * x[vi]; }
        y[ui] = (c - 1) * x[ui] + acc; }
      return y; };
    let x = Array.from({ length: m }, (_, i) => Math.sin(i + 1) + 0.3 * Math.cos(2 * i + 1));
    const deflate = (v: number[]): void => { let dot = 0; for (let i = 0; i < m; i++) dot += v[i] * w0[i]; for (let i = 0; i < m; i++) v[i] -= dot * w0[i]; };
    deflate(x); let nx = Math.hypot(...x) || 1; x = x.map((v) => v / nx);
    let lamM = 0;
    for (let it = 0; it < 400; it++) { let y = mul(x); deflate(y);
      nx = Math.hypot(...y); if (nx < 1e-12) break;
      y = y.map((v) => v / nx);
      const My = mul(y); let num = 0; for (let i = 0; i < m; i++) num += y[i] * My[i];
      lamM = num; x = y; }
    return Math.max(0, Math.min(2, c - lamM)); }
  const lambda2 = fiedler(gc);
  const maxDeg = Math.max(0, ...A.map((row) => row.filter((w) => w > 0).length));
  const starRatio = n > 1 ? maxDeg / (n - 1) : 0;
  const nbr: Array<Set<number>> = Array.from({ length: n }, () => new Set<number>());
  for (const [u, v] of E) { nbr[u].add(v); nbr[v].add(u); }
  const avgDeg = n > 0 ? (2 * E.length) / n : 0;
  let cSum = 0, cCount = 0;
  for (let u = 0; u < n; u++) { const ns = [...nbr[u]]; const k = ns.length;
    if (k < 2) continue;
    let links = 0;
    for (let i = 0; i < k; i++) for (let j = i + 1; j < k; j++) if (nbr[ns[i]].has(ns[j])) links++;
    cSum += links / ((k * (k - 1)) / 2); cCount++; }
  const clustering = cCount ? cSum / cCount : 0;
  const big: number[] = [];
  for (let i = 0; i < n; i++) if (compSizes[comp[i]] === largest) big.push(i);
  let pathSum = 0, pathPairs = 0;
  for (const s of big) { const dist = new Array(n).fill(-1); dist[s] = 0; const q = [s];
    for (let qi = 0; qi < q.length; qi++) { const u = q[qi]; for (const v of nbr[u]) if (dist[v] < 0) { dist[v] = dist[u] + 1; q.push(v); } }
    for (const t of big) if (t !== s && dist[t] > 0) { pathSum += dist[t]; pathPairs++; } }
  const avgPath = pathPairs ? pathSum / pathPairs : 0;
  const cRand = n > 0 ? avgDeg / n : 0;
  const lRand = avgDeg > 1 ? Math.log(Math.max(2, largest)) / Math.log(avgDeg) : 0;
  const sigma = cRand > 0 && avgPath > 0 && lRand > 0 ? (clustering / cRand) / (avgPath / lRand) : 0;
  return {
    nodes: n, edges: E.length, components: nc, largest_component_frac: n > 0 ? Math.round((largest / n) * 1000) / 1000 : 0,
    islet_nodes: n - largest, fiedler_lambda2: Math.round(lambda2 * 1e4) / 1e4,
    star_ratio: Math.round(starRatio * 1e4) / 1e4, cheeger_upper: Math.round(Math.sqrt(2 * lambda2) * 1e4) / 1e4,
    headroom: Math.round(lambda2 * (1 - starRatio) * 1e4) / 1e4, avg_degree: Math.round(avgDeg * 100) / 100,
    clustering: Math.round(clustering * 1e4) / 1e4, avg_path_length: Math.round(avgPath * 100) / 100, small_world_sigma: Math.round(sigma * 100) / 100, }; }
const full = analyze(rows);
const genuine = analyze(rows.filter((r: any) => isGenuineEdge(r)));
const lambda1 = genuine.fiedler_lambda2;
const stabilityHeadroom = rhoGrow === null ? null : Math.round((lambda1 - rhoGrow) * 1e6) / 1e6;
const stabilityRatio = rhoGrow === null || rhoGrow === 0 ? null : Math.round((lambda1 / rhoGrow) * 1e4) / 1e4;
const LIVE_WINDOW_HOURS = 24;
const normId = (s: string) => (s || "").replace(/^activity:/, "").replace(/[⟨⟩`]/g, "").trim();
let liveSet: Set<string> | null = null;
try {
  const liveRows = (await q(
    `SELECT VALUE activity_id FROM v_paradigm_execution_traces WHERE executed_at >= time::now() - ${LIVE_WINDOW_HOURS}h AND success = true LIMIT 60000;`,
  ))[0]?.result ?? [];
  liveSet = new Set((liveRows as string[]).map(normId));
} catch { liveSet = null; }
const bothLive = (r: any) => liveSet !== null && liveSet.has(normId(r.parent_activity_id)) && liveSet.has(normId(r.child_activity_id));
const liveGenuine = liveSet === null ? null : analyze(rows.filter((r: any) => isGenuineEdge(r) && bothLive(r)));
const liveLambda1 = liveGenuine ? liveGenuine.fiedler_lambda2 : null;

const out = {
  at: new Date().toISOString(), ...full, genuine, live_genuine: liveGenuine,
  live_lambda1: liveLambda1, rho_grow: rhoGrow, rho_grow_mints_per_hour: rhoMintsPerHour, rho_grow_window_hours: RHO_WINDOW_HOURS,
  uninformed_cells: vpmUninformed, cell_population: vpmTotal, lambda1_for_inequality: lambda1, stability_headroom: stabilityHeadroom,
  stability_ratio: stabilityRatio, inequality_holds: stabilityHeadroom === null ? null : stabilityHeadroom >= 0, };
console.log(JSON.stringify(out, null, 2));

try { const f = "/workspace/metrics/spectral-gap.jsonl";
  await Bun.write(Bun.file(f), (await Bun.file(f).exists() ? await Bun.file(f).text() : "") + JSON.stringify(out) + "\n");
} catch { /* tolerant */ }

try { const store = (process.env["ACTIVITY_API_ENDPOINT"] ?? process.env["ACTIVITY_API_URL"] ?? "http://127.0.0.1:8080").replace(/\/+$/, "");
  const key = process.env["METABOB_API_KEY"] ?? process.env["API_KEY"] ?? "";
  const res = await fetch(`${store}/v2/activities/observable`, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...(key ? { Authorization: `ApiKey ${key}` } : {}) },
    body: JSON.stringify({ kind: "stability", body: out }), signal: AbortSignal.timeout(15_000), });
  console.log(`[spectral-gap] published substrateObservable(kind=stability) -> ${res.status}`);
} catch (e) {
  console.warn(`[spectral-gap] observable publish failed (non-fatal): ${(e as Error).message}`);
}
