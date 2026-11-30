#!/usr/bin/env bash
# walk-owner-seed-alignment.test.sh: Phase 3 (A4 + A5) alignment checks for walk-owner-seed.ts.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SEED="$ROOT/scripts/substrate/walk-owner-seed.ts"
BUN="$(command -v bun || echo /usr/local/bin/bun)"
[ -n "$("$BUN" -e 'console.log(process.versions.bun ?? "")' 2>/dev/null)" ] || { echo "FAIL - cannot judge: no bun at $BUN"; exit 1; }
W="$(mktemp -d "${TMPDIR:-/tmp}/seed-alignment.XXXXXX")" || { echo "FAIL - mktemp"; exit 1; }
trap 'rm -rf "$W"' EXIT
cp "$SEED" "$W/walk-owner-seed.ts"
LOC="$(wc -l < "$SEED" | tr -d ' ')"
cat > "$W/drive.ts" <<'TS'
type Row = Record<string, any>;
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { "Content-Type": "application/json" } });

const runScenario = async (initialRows: Row[], policy: Row | null) => {
  const rows: Row[] = initialRows.map((r) => ({ ...r }));
  const policyWrites: Row[] = [];
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      const pointer = (((await req.json().catch(() => ({}))) as Row).pointer ?? {}) as Row;
      if (pointer.type === "record_read") {
        return json(rows.filter((r) => r.shape === pointer.shape && Object.entries((pointer.where ?? {}) as Row).every(([k, v]) => String(r[k]) === String(v))));
      }
      if (pointer.type === "record_write") {
        const nextSeq = rows.reduce((m, r) => Math.max(m, typeof r.seq === "number" ? r.seq : 0), 0) + 1;
        const row = { ...pointer.row, id: `row-${rows.length + 1}`, seq: nextSeq, writer: pointer.writer, role: pointer.role };
        rows.push(row);
        return json(row);
      }
      if (pointer.type === "llmModelPolicy" && policy !== null) return json({ resolved: true, shape: "llmModelPolicy", body: policy });
      if (pointer.type === "llmModelPolicy_write" && policy !== null) {
        policyWrites.push(pointer);
        if ("denied_models" in pointer) policy.denied_models = pointer.denied_models;
        if ("fallback_order" in pointer) policy.fallback_order = pointer.fallback_order;
        return json({ resolved: true, shape: "llmModelPolicyWriteResult", body: { rev: policyWrites.length + 1 } });
      }
      return json({ error: "Not found" }, 404);
    },
  });
  const seed = async () => {
    const p = Bun.spawn([process.execPath, `${import.meta.dir}/walk-owner-seed.ts`], {
      env: { PATH: process.env.PATH ?? "", DISCOVERY_URL: `http://127.0.0.1:${server.port}`, METABOB_API_KEY: "mb-align-" + "k".repeat(32) },
      stdout: "pipe", stderr: "pipe",
    });
    const killer = setTimeout(() => p.kill(), 60_000);
    const code = await p.exited;
    clearTimeout(killer);
    return code;
  };
  const firstCode = await seed();
  const afterFirst = rows.length;
  const writesAfterFirst = policyWrites.length;
  const secondCode = await seed();
  const afterSecond = rows.length;
  const writesAfterSecond = policyWrites.length;
  server.stop(true);
  return { firstCode, secondCode, rows, afterFirst, afterSecond, policyWrites, writesAfterFirst, writesAfterSecond };
};

let failed = 0;
const leg = (ok: boolean, what: string) => { console.log(`${ok ? "ok  " : "FAIL"} - ${what}`); if (!ok) failed++; };

const oldDeepseek: Row = {
  shape: "channel", id: "ch-old", seq: 1, writer: "owner", role: "owner",
  calls: [{ pointer: { type: "llm_completion", model: "deepseek/deepseek-v4-pro-0813", max_tokens: 16384 }, input_field: "prompt", output_field: "content", producer_field: "model" }],
};
const stalePolicy: Row = { rev: 1, denied_models: [":free"], fallback_order: ["google/gemini-2.5-flash", "vendor/trial:free", "vendor/custom-paid"] };
const s1 = await runScenario([oldDeepseek], stalePolicy);
const schemaOf = (rows: Row[], target: string, variant = "") =>
  rows.filter((r) => r.shape === "shape_schema" && r.target === target && String(r.variant ?? "") === variant).at(-1);

const newChannels = s1.rows.slice(1).filter((r) => r.shape === "channel");
const activeChannels = newChannels.filter((r) => r.retired !== true);
const retiredChannels = newChannels.filter((r) => r.retired === true);
leg(
  s1.firstCode === 0 && activeChannels.length === 2
    && JSON.stringify(activeChannels.map((c) => c.calls?.[0]?.pointer)) === JSON.stringify([
      { type: "llm_completion", model: "google/gemini-3.8-flash", max_tokens: 16384 },
      { type: "llm_completion", model: "z-ai/glm-5.3", max_tokens: 16384 },
    ])
    && retiredChannels.length === 1 && retiredChannels[0].calls?.[0]?.pointer?.model === "deepseek/deepseek-v4-pro-0813",
  "(a) SOTA 2-family channels written (google/gemini-3.8-flash, z-ai/glm-5.3, max_tokens 16384) and dropped deepseek retired",
);

const req = schemaOf(s1.rows, "request", "");
const reqGap = schemaOf(s1.rows, "request", "gap");
leg(
  [req, reqGap].every((r) =>
    r?.rank_context === true && r?.context_budget === 98304
    && r?.schema?.properties?.calls?.minItems === 1 && r?.schema?.properties?.calls?.maxItems === 6
    && JSON.stringify(r?.schema?.properties?.calls?.items?.properties?.shape?.["x-shape-in"]) === JSON.stringify({ read: "shapeDescriptions", keys_of: "content.shape_inputs" })
    && r?.schema?.properties?.pointer !== undefined
    && [r?.context ?? []].flat().some((e: Row) => e?.shape === "walkTreesReclaim" && e?.keep === true)
    && [r?.context ?? []].flat().some((e: Row) => e?.shape === "posteriorDriftReport" && e?.keep === true)
    && JSON.stringify(r?.schema?.properties?.uses) === JSON.stringify({ type: "array", items: { type: "string", "x-shown": "drop" } })),
  "(b) request ('' and 'gap') support Ephemeral Floor A4 calls[1..6], operational kept shapes (walkTreesReclaim, posteriorDriftReport), pointer, uses drop, rank_context, context_budget 98304",
);

const tmpl = schemaOf(s1.rows, "activity_template", "");
const tmplGap = schemaOf(s1.rows, "activity_template", "gap");
const openSchema = schemaOf(s1.rows, "shape_schema", "open");
const lvPlain = schemaOf(s1.rows, "land_verdict", "");
const lvGap = schemaOf(s1.rows, "land_verdict", "gap");
leg(
  JSON.stringify(tmpl?.inputs) === JSON.stringify([{ shape: "owner_template_seed" }])
    && tmplGap === undefined && !!openSchema
    && String(lvPlain?.description ?? "").includes("suite.passed")
    && String(lvGap?.description ?? "").includes("suite.passed"),
  "(c) minimal unoffered activity_template stub (owner_template_seed), no LLM gap template variant, shape_schema/open present, and land_verdict ('' and 'gap') grade r 0 on suite.passed false",
);

const standingTemplates = s1.rows.filter((r) => r.shape === "activity_template");
const standingRhythms = s1.rows.filter((r) => r.shape === "rhythm" && typeof r.template === "string");
const standingShapes = standingTemplates.map((t) => t.calls?.[0]?.shape).sort();
leg(
  JSON.stringify(standingShapes) === JSON.stringify(["posterior_drift_check", "trace_compile", "walk_failure_detect", "walk_trees_reclaim"])
    && standingTemplates.every((t) => standingRhythms.some((rh) => rh.template === t.id && rh.weight === 8 && rh.every_rows === (["trace_compile", "posterior_drift_check"].includes(t.calls?.[0]?.shape) ? 60 : 240))),
  "(d) 4 standing activity_template+rhythm pairs seeded with weight 8 (walk_trees_reclaim, walk_failure_detect @240; trace_compile, posterior_drift_check @60)",
);

leg(s1.secondCode === 0 && s1.afterSecond === s1.afterFirst, `(e) second run is strictly idempotent (${s1.afterFirst} then ${s1.afterSecond} rows)`);

const fbWrite = s1.policyWrites.find((w) => "fallback_order" in w);
leg(
  s1.writesAfterFirst === 1 && s1.writesAfterSecond === 1
    && Array.isArray(fbWrite?.fallback_order) && fbWrite.fallback_order[0] === "google/gemini-3.8-flash"
    && fbWrite.fallback_order[1] === "z-ai/glm-5.3" && fbWrite.fallback_order.every((m: string) => !m.includes(":free")),
  "(f1) stale fallback_order refreshed once with SOTA prefix and :free entries removed",
);

const s2 = await runScenario([], { rev: 1, denied_models: [":free"] });
leg(s2.firstCode === 0 && s2.writesAfterFirst === 0 && s2.writesAfterSecond === 0, "(f2) policy without fallback_order triggers zero fallback_order writes");

const selCredits = s1.rows.filter((r) => r.shape === "credits" && r.target === "selection").at(-1);
const rootCredits = s1.rows.filter((r) => r.shape === "credits" && r.target === "root").at(-1);
const tmplCredits = s1.rows.filter((r) => r.shape === "credits" && r.target === "activity_template").at(-1);
const stabCredits = s1.rows.filter((r) => r.shape === "credits" && r.target === "stability").at(-1);
const gapCredits = s1.rows.filter((r) => r.shape === "credits" && r.target === "gap").at(-1);
leg(
  selCredits?.surprise_threshold === 1.5 && selCredits?.surprise_decay === 0.5 && selCredits?.durability_window_s === 3600 && selCredits?.w_use_win === 0.2
    && !!rootCredits && tmplCredits?.offer_at === 2 && stabCredits?.window_s === 3600 && gapCredits?.by_call === "git_land",
  "(g) credits rows match Phase 3.2 parameters (selection w_use_win 0.2, durability_window_s 3600, root, activity_template offer_at 2, stability, gap)",
);

const serialized = JSON.stringify(s1.rows);
leg(
  !serialized.includes("x-latest")
    && s1.rows.filter((r) => r.shape === "news_key" || r.shape === "clone_binding").length === 0
    && s1.rows.filter((r) => r.shape === "shape_schema" && r.target === "attempt_explanation").length === 0
    && s1.rows.filter((r) => r.shape === "requires").length === 2,
  "(h) Gen-1 DSL baggage purged (0 x-latest, 0 news_key, 0 clone_binding, 0 attempt_explanation, only 2 git_worktree requires rows)",
);

const staleReq1: Row = { shape: "requires", id: "req-old-1", seq: 1, role: "owner", for: "git_diff", needs: "gitCommitResult", where: { tree: { "x-latest": "gitDiff" } } };
const staleReq2: Row = { shape: "requires", id: "req-old-2", seq: 2, role: "owner", for: "git_land", needs: "land_verdict", where: { tree: { "x-latest": "gitDiff" }, r: 1 } };
const staleReq3: Row = { shape: "requires", id: "req-old-3", seq: 4, role: "owner", for: "walk_trees_reclaim", needs: "gap", where: { gap_id: "pull-sync-walk-trees-unreclaimed", status: "open" } };
const staleReq4: Row = { shape: "requires", id: "req-old-4", seq: 5, role: "owner", for: "gap_recheck", needs: "gitLand", where: { call_id: { "x-pointer": "call_id" } }, group: "landed" };
const staleTplGap: Row = { shape: "shape_schema", id: "ss-old-gap", seq: 3, role: "owner", target: "activity_template", variant: "gap", inputs: [{ shape: "gap", where: { status: "closed" } }], schema: { type: "object" } };
const sLive = await runScenario([staleReq1, staleReq2, staleReq3, staleReq4, staleTplGap], stalePolicy);
const latestReqMap = new Map<string, Row>();
for (const r of sLive.rows) if (r.shape === "requires") latestReqMap.set(`${r.for}|${r.needs}`, r);
const latestStaleGapSchema = sLive.rows.filter((r) => r.shape === "shape_schema" && r.target === "activity_template" && r.variant === "gap").at(-1);
const cwUnscoped = schemaOf(sLive.rows, "change_wanted", "unscoped");
const reclaimTpl = sLive.rows.find((r) => r.shape === "activity_template" && r.calls?.[0]?.shape === "walk_trees_reclaim");
leg(
  sLive.firstCode === 0 && sLive.secondCode === 0 && sLive.afterSecond === sLive.afterFirst
    && latestReqMap.get("git_diff|gitCommitResult")?.retired === true
    && latestReqMap.get("git_land|land_verdict")?.retired === true
    && latestReqMap.get("walk_trees_reclaim|gap")?.retired === true
    && latestReqMap.get("gap_recheck|gitLand")?.retired === true
    && latestReqMap.get("git_worktree|change_wanted")?.retired !== true
    && latestStaleGapSchema?.inputs?.[0]?.shape === "owner_template_seed"
    && Array.isArray(cwUnscoped?.context) && !cwUnscoped.context.includes("hop")
    && JSON.stringify(reclaimTpl?.sig?.out) === JSON.stringify(["walkTreesReclaim"]),
  "(i) live-node upgrade retires pre-Phase-3 x-latest + walk_trees_reclaim|gap + gap_recheck|gitLand requires + activity_template/gap idempotently, fixes walkTreesReclaim, drops hop from change_wanted/unscoped",
);

process.exit(failed === 0 ? 0 : 1);
TS
[ "$LOC" -le 450 ] && echo "ok   - walk-owner-seed.ts LOC $LOC <= 450" || { echo "FAIL - walk-owner-seed.ts LOC $LOC > 450"; exit 1; }
out="$(cd "$W" && "$BUN" "$W/drive.ts" 2>&1)"; rc=$?
printf '%s\n' "$out" | grep -E '^(ok  |FAIL) - '
[ "$rc" -eq 0 ] && { echo; echo PASS; exit 0; }
echo; echo "FAILED"; exit 1
