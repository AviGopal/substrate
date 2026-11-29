import { readFileSync } from "node:fs";
const ENABLED = (process.env["SELF_DEV_TREND"] ?? "1") !== "0";
if (!ENABLED) { console.log("[self-dev-trend] disabled"); process.exit(0); }
let NS = "activity-system", DB = "learning_loop", URL = "http://localhost:8000", USER = "root", PASS = "root";
try { const env = readFileSync("/etc/substrate/env", "utf8");
  for (const line of env.split("\n")) {
    const m = line.match(/^\s*(?:export\s+)?([A-Z_]+)\s*=\s*"?([^"\n]*)"?\s*$/);
    if (!m) continue;
    const [, k, v] = m;
    if (k === "SURREAL_URL") URL = v;
    else if (k === "SURREAL_USER" || k === "SURREALDB_USERNAME") USER = v;
    else if (k === "SURREAL_PASS" || k === "SURREALDB_PASSWORD") PASS = v;
    else if (k === "SURREAL_NS") NS = v;
    else if (k === "SURREAL_DB") DB = v; }
} catch { /* fall back to defaults */ }
async function q(sql: string): Promise<any[] | null> {
  for (let attempt = 0; attempt < 3; attempt++) {
    try {
      const r = await fetch(`${URL}/sql`, {
        method: "POST", headers: {
          Accept: "application/json", "Content-Type": "text/plain", "Surreal-NS": NS, "Surreal-DB": DB,
          Authorization: "Basic " + Buffer.from(`${USER}:${PASS}`).toString("base64"),
        }, body: sql, });
      const j = JSON.parse(await r.text());
      const last = j[j.length - 1];
      if (last?.status === "OK") return last.result;
    } catch { /* retry */ }
    await new Promise((res) => setTimeout(res, 250 * (attempt + 1))); }
  return null; }
function num(rows: any[] | null, key: string): number | null { if (!rows || rows.length === 0) return null;
  const v = rows[0]?.[key];
  return typeof v === "number" ? v : null; }
const psiCells = num(await q("SELECT count() AS c FROM successor_features GROUP ALL;"), "c");
const psiMulti = num(await q("SELECT count() AS c FROM successor_features WHERE array::len(object::keys(vector)) > 1 GROUP ALL;"), "c");
const psiSampled = num(await q("SELECT count() AS c FROM successor_features WHERE sample_count > 1 GROUP ALL;"), "c");
const edges = num(await q("SELECT count() AS c FROM activity_composition_graph WHERE edge_kind = 'genuine' GROUP ALL;"), "c");
const reach = await q("SELECT math::sum(success_count) AS r, math::sum(execution_count) AS a FROM goal_execution_paths GROUP ALL;");
const reaches = num(reach, "r");
const attempts = num(reach, "a");
const wReach = await q("SELECT math::sum(success_count) AS r, math::sum(execution_count) AS a FROM goal_execution_paths WHERE updated_at > time::now() - 6h GROUP ALL;");
const out = {
  at: new Date().toISOString(), psi_cells: psiCells, psi_multishape: psiMulti, psi_multisampled: psiSampled,
  genuine_edges: edges, reach_cum: reaches !== null && attempts ? Math.round((reaches / attempts) * 1e4) / 1e4 : null,
  reaches_cum: reaches, attempts_cum: attempts, reach_6h: num(wReach, "r") !== null && num(wReach, "a") ? Math.round((num(wReach, "r")! / num(wReach, "a")!) * 1e4) / 1e4 : null, };
console.log(JSON.stringify(out));
try { const f = "/workspace/metrics/self-development-trend.jsonl";
  const prev = await Bun.file(f).exists() ? await Bun.file(f).text() : "";
  await Bun.write(Bun.file(f), prev + JSON.stringify(out) + "\n");
} catch { /* tolerant */ }
