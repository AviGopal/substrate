const KEY = process.env.METABOB_API_KEY ?? "";
const DEV = (process.env.DEV_VESSEL_ENDPOINT || "http://127.0.0.1:8090").replace(/\/$/, "") + "/v2/impulses/resolve";
const REPAIR = process.env.REPAIR === "1";
const ALLOWLIST = ["model-reality-audit.timer", "spectral-gap.timer", "observe-orthogonal-refresh.timer",
  "self-recovery.timer", "self-repair-operational.timer", "substrate-pull-sync.timer", ];
function sh(cmd: string[], timeoutMs = 10000): { ok: boolean; out: string } {
  try { const p = Bun.spawnSync(cmd, { stdout: "pipe", stderr: "pipe", timeout: timeoutMs });
    return { ok: p.exitCode === 0, out: new TextDecoder().decode(p.stdout).trim() };
  } catch (e) { return { ok: false, out: (e as Error).message }; } }
async function emitGap(gap: Record<string, unknown>) {
  try {
    await fetch(DEV, {
      method: "POST",
      headers: { "Content-Type": "application/json", ...(KEY ? { Authorization: `ApiKey ${KEY}` } : {}) },
      body: JSON.stringify({ impulse: { pointer: { type: "substrateGap_write", gap } } }), signal: AbortSignal.timeout(10000), });
  } catch (e) { console.warn("[self-repair] emit failed:", (e as Error).message); } }
const now = new Date().toISOString();
const inactive = ALLOWLIST.filter((t) => { if (sh(["systemctl", "is-enabled", t]).out === "masked") return false;
  return sh(["systemctl", "is-active", t]).out !== "active"; });
const repaired: string[] = [];
const failed: string[] = [];
for (const t of inactive) {
  if (!REPAIR) { console.log(`[self-repair] DRY-RUN would enable --now ${t}`); continue; }
  const r = sh(["systemctl", "enable", "--now", t], 15000);
  const active = sh(["systemctl", "is-active", t]).out === "active";
  if (r.ok && active) { repaired.push(t); console.log(`[self-repair] re-enabled ${t}`); }
  else { failed.push(t); console.warn(`[self-repair] FAILED to re-enable ${t}: ${r.out}`); }
}
if (REPAIR && repaired.length) {
  await emitGap({
    id: `self-repair:timers:${now}`,
    category: "operational_health", source: "substrate_self_repair",
    summary: `Autonomously re-enabled ${repaired.length} inactive allowlisted timer(s): ${repaired.join(", ")} — closed without operator intervention.`,
    detected_at: now, status: "resolved", classification_metadata: { detector: "self_repair_operational", repaired, action: "systemctl enable --now" }, });
  await emitGap({
    id: "self-op-health:self_correction_timer_inactive", category: "operational_health", source: "substrate_self_repair",
    summary: `Resolved: inactive self-correction/measurement timers re-enabled (${repaired.join(", ")}).`,
    detected_at: now, status: "resolved", classification_metadata: { detector: "self_repair_operational", repaired }, }); }
console.log(JSON.stringify({
  repair_enabled: REPAIR, inactive_at_start: inactive, repaired, failed, }, null, 2));
console.log(`[self-repair-operational] DONE — ${repaired.length} repaired, ${failed.length} failed, repair=${REPAIR}`);
