#!/usr/bin/env bun
const PASS = process.env.SURREAL_PASS || "";
const sqlAuth = "Basic " + Buffer.from(`root:${PASS}`).toString("base64");
async function sql(q: string): Promise<any[]> {
  const r = await fetch("http://127.0.0.1:8000/sql", { method: "POST",
    headers: { Accept: "application/json", "Surreal-NS": "activity-system", "Surreal-DB": "learning_loop", Authorization: sqlAuth, "Content-Type": "text/plain" }, body: q });
  return (await r.json()).map((s: any) => s.result); }
const CAP = Number(process.env.RECOVER_CAP ?? 60);
const DRY = process.env.RECOVER_DRY === "1";
const [rows] = await sql(`SELECT id, input_shapes, output_shapes, tasks FROM activity WHERE proposed != true LIMIT 3000;`);
const isHook = (s: string) => /validator-dispatch|slot-binding/.test(s || "");
const sig = (a: any): string => { const ins = [...(a.input_shapes || [])].sort().join(",");
  const outs = [...(a.output_shapes || [])].sort().join(",");
  const tasks = (a.tasks || []).map((t: any) =>
    `${t.resolver || ""}::${JSON.stringify(t.config ?? {})}::${(t.prompt?.template ?? "").trim()}`).join(">>");
  return `${ins}|${outs}|${tasks}`;
};
const RECOVER_CUT = new Date(Date.now() - 30 * 24 * 3600_000).toISOString();
const [execs] = await sql(`SELECT activity_id, count() AS n FROM v_paradigm_execution_traces WHERE executed_at >= type::datetime("${RECOVER_CUT}") GROUP BY activity_id;`);
const execN = new Map<string, number>((execs || []).map((r: any) => [r.activity_id, r.n ?? 0]));
const keyOf = (id: unknown): string => String(id ?? "").replace(/^activity:/, "").replace(/^[⟨`]/, "").replace(/[⟩`]$/, "");
const countOf = (a: any): number => execN.get(keyOf(a.id)) ?? 0;
const families = new Map<string, any[]>();
for (const a of rows || []) { if (!a.id || isHook(a.id)) continue;
  const s = sig(a);
  if (s === "||") continue;
  if (!families.has(s)) families.set(s, []);
  families.get(s)!.push(a); }
let demoted = 0; let withCounts = 0; const report: any[] = [];
for (const [s, members] of families) { if (members.length < 2 || demoted >= CAP) continue;
  members.sort((x, y) => countOf(y) - countOf(x));
  const canonical = members[0];
  if (countOf(canonical) > 0) withCounts++;
  const redundant = members.slice(1, 1 + (CAP - demoted));
  for (const r of redundant) {
    if (!DRY) await sql(`UPDATE ${r.id.startsWith("activity:") ? r.id : `activity:\`${r.id}\``} SET proposed = true, deduped_into = ${JSON.stringify(canonical.id)}, deduped_at = time::now();`);
    demoted++; }
  report.push({ signature: s.slice(0, 60), family_size: members.length, kept: canonical.id, demoted: redundant.length }); }
const out = { at: new Date().toISOString(), dry_run: DRY, demoted, families_collapsed: report.length, families_with_counts: withCounts,
  top: report.sort((a, b) => b.family_size - a.family_size).slice(0, 6) };
console.log(JSON.stringify(out, null, 2));
try { const f = "/workspace/metrics/coherence-recover.jsonl"; await Bun.write(Bun.file(f), (await Bun.file(f).exists() ? await Bun.file(f).text() : "") + JSON.stringify({ at: out.at, dry_run: DRY, demoted, families_collapsed: report.length }) + "\n"); } catch {}
