#!/usr/bin/env bun
const PASS = process.env.SURREAL_PASS || "";
const sqlAuth = "Basic " + Buffer.from(`root:${PASS}`).toString("base64");
async function sql(q: string): Promise<any[]> {
  const r = await fetch("http://127.0.0.1:8000/sql", { method: "POST",
    headers: { Accept: "application/json", "Surreal-NS": "activity-system", "Surreal-DB": "learning_loop", Authorization: sqlAuth, "Content-Type": "text/plain" }, body: q });
  return (await r.json()).map((s: any) => s.result); }
const SAMPLE = Number(process.env.COHERENCE_SAMPLE ?? 160);
const [total] = await sql(`SELECT count() FROM activity WHERE proposed != true GROUP ALL;`);
const totalN = total?.[0]?.count ?? 0;
const [rows] = await sql(`SELECT id, name, input_shapes, output_shapes FROM activity WHERE proposed != true LIMIT ${SAMPLE};`);
const isHook = (s: string) => /validator-dispatch|slot-binding/.test(s || "");
const acts = (rows || []).filter((a: any) => a.id && !isHook(a.id));
const sigs = acts.map((a: any) => `${(a.name || a.id).slice(0, 80)} :: in:${(a.input_shapes||[]).join(",")} out:${(a.output_shapes||[]).join(",")}`);
const er = await fetch("http://127.0.0.1:8260/v2/impulses/resolve", { method: "POST",
  headers: { "Content-Type": "application/json", ...(process.env.METABOB_API_KEY ? { Authorization: `ApiKey ${process.env.METABOB_API_KEY}` } : {}) },
  body: JSON.stringify({ impulse: { pointer: { type: "embed", texts: sigs } } }) });
if (er.status === 401) {
  console.error("credential refused (401) — key stale? coherence-metric: concept-db refused the node key; coherence unknown (environment)");
  console.log(JSON.stringify({ at: new Date().toISOString(), verdict: "unknown", environment: "credential refused (401) — key stale?" }));
  process.exit(0); }
const embeds: number[][] = ((await er.json()).content || []).map((c: any) => c.embedding);
const norm = (v: number[]) => { let s = 0; for (const x of v) s += x * x; const n = Math.sqrt(s) || 1; return v.map((x) => x / n); };
const E = embeds.map(norm);
let maxC = 0, sumC = 0, pairs = 0, high = 0;
const redundant: Array<{ a: string; b: string; cosine: number }> = [];
for (let i = 0; i < E.length; i++) for (let j = i + 1; j < E.length; j++) { let d = 0; for (let k = 0; k < E[i].length; k++) d += E[i][k] * E[j][k];
  if (d > maxC) maxC = d; sumC += d; pairs++;
  if (d > 0.9) { high++; redundant.push({ a: acts[i].id, b: acts[j].id, cosine: Math.round(d * 1e4) / 1e4 }); } }
redundant.sort((x, y) => y.cosine - x.cosine);
const topRedundant = redundant.slice(0, 40);
const out = {
  at: new Date().toISOString(), n_sampled: E.length, total_activities: totalN,
  mutual_coherence: Math.round(maxC * 1e4) / 1e4, mean_coherence: pairs ? Math.round((sumC / pairs) * 1e4) / 1e4 : 0,
  high_coherence_frac: pairs ? Math.round((high / pairs) * 1e4) / 1e4 : 0, redundant_pair_count: redundant.length, };
console.log(JSON.stringify({ ...out, top_redundant: topRedundant.slice(0, 8) }, null, 2));
try { const f = "/workspace/metrics/coherence.jsonl"; await Bun.write(Bun.file(f), (await Bun.file(f).exists() ? await Bun.file(f).text() : "") + JSON.stringify(out) + "\n"); } catch { /* tolerant */ }
try { await Bun.write("/workspace/metrics/coherence-candidates.json", JSON.stringify({ at: out.at, candidates: topRedundant }, null, 2)); } catch { /* tolerant */ }
