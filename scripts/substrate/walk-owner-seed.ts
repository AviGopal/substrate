#!/usr/bin/env bun
// walk-owner-seed.ts — write the walk vessels' owner rows (SPEC-V3 §9 step 3.2 / A5).
// Idempotent: every row goes through discovery's /resolve by shape; no address is read or written.
const DISCOVERY_URL = process.env.DISCOVERY_URL ?? "http://127.0.0.1:8100";
const KEY = process.env.METABOB_API_KEY;
const OWNER = "owner";
export const CHANNEL_MODELS = ["google/gemini-3.8-flash", "z-ai/glm-5.3"];
export const CHANNEL_MAX_TOKENS = 16384;
const MAX_SEQ = 9007199254740991;
const READY_WAIT_MS = 300_000;
const READY_RETRY_MS = 2_000;
const SWEEP_ROWS = 240;
const WHY_MAX = 800;

type Row = Record<string, unknown>;
export interface PlannedChannelWrite { row: Row; label: string }

export function channelKey(row: Row): string {
  const calls = Array.isArray(row.calls) ? (row.calls as Row[]) : undefined;
  const ptr = calls?.[0] && typeof calls[0] === "object" ? (calls[0].pointer as Row | undefined) : undefined;
  const model = ptr && typeof ptr === "object" ? ptr.model : undefined;
  return typeof model === "string" && model !== "" ? model : JSON.stringify(row.calls ?? null);
}

export function channelCallsFor(model: string, maxTokens = CHANNEL_MAX_TOKENS): Row[] {
  return [{ pointer: { type: "llm_completion", model, max_tokens: maxTokens }, input_field: "prompt", output_field: "content", producer_field: "model" }];
}

function latestChannelsByKey(rows: readonly Row[]): Map<string, Row> {
  const seqOf = (r: Row): number => (typeof r.seq === "number" && Number.isFinite(r.seq) ? r.seq : Number.NEGATIVE_INFINITY);
  const latest = new Map<string, Row>();
  for (const r of [...rows].sort((a, b) => { const sa = seqOf(a), sb = seqOf(b); return sa === sb ? 0 : sa - sb; })) {
    if (r.shape === undefined || r.shape === "channel") latest.set(channelKey(r), r);
  }
  return latest;
}

export function planChannelWrites(existing: readonly Row[], desired: readonly string[] = CHANNEL_MODELS, maxTokens = CHANNEL_MAX_TOKENS): PlannedChannelWrite[] {
  const latestByKey = latestChannelsByKey(existing);
  const writes: PlannedChannelWrite[] = [];
  const desiredKeys = new Set<string>();
  for (const model of desired) {
    const calls = channelCallsFor(model, maxTokens);
    const desiredRow: Row = { shape: "channel", calls };
    const key = channelKey(desiredRow);
    if (desiredKeys.has(key)) continue;
    desiredKeys.add(key);
    const latest = latestByKey.get(key);
    if (latest === undefined || latest.retired === true || JSON.stringify(latest.calls) !== JSON.stringify(calls)) {
      writes.push({ row: desiredRow, label: `channel ${model}` });
    }
  }
  for (const [key, latest] of latestByKey) {
    if (desiredKeys.has(key) || latest.retired === true) continue;
    const calls = Array.isArray(latest.calls) ? (latest.calls as Row[]) : undefined;
    const ptr = calls?.[0] && typeof calls[0] === "object" ? (calls[0].pointer as Row | undefined) : undefined;
    if (ptr?.type === "llm_completion") writes.push({ row: { shape: "channel", calls: latest.calls, retired: true }, label: `channel ${key} (retired)` });
  }
  return writes;
}

async function post(url: string, payload: object): Promise<unknown> {
  const r = await fetch(url, { method: "POST", headers: { "Content-Type": "application/json", Authorization: `ApiKey ${KEY}` }, body: JSON.stringify(payload), signal: AbortSignal.timeout(15_000) });
  if (!r.ok) throw new Error(`${url} ${r.status}: ${(await r.text()).slice(0, 300)}`);
  return r.json();
}

const records = (shape: string, pointer: object): Promise<unknown> =>
  post(new URL("/resolve", DISCOVERY_URL).href, { pointer: { ...pointer, type: shape } });

const read = async (shape: string, where?: Row): Promise<Row[]> => {
  for (const deadline = Date.now() + READY_WAIT_MS; ; ) {
    const a = await records("record_read", { shape, ...(where ? { where } : {}) });
    const rows = Array.isArray(a) ? a : (a as { content?: unknown } | null)?.content;
    if (Array.isArray(rows)) return rows as Row[];
    if (Date.now() > deadline) throw new Error(`records answered no list of ${shape} rows for ${READY_WAIT_MS} ms`);
    console.log(`[walk-owner-seed] records answered no list of ${shape} rows; reading again`);
    await Bun.sleep(READY_RETRY_MS);
  }
};

async function ensure(row: Row, where: Row | undefined, label: string): Promise<string | undefined> {
  const rows = await read(row.shape as string, where);
  const same = (r: Row) => Object.keys(row).every((k) => JSON.stringify(r[k]) === JSON.stringify(row[k]));
  const latest = where ? rows[rows.length - 1] : rows.find(same);
  if (latest && same(latest)) { console.log(`[walk-owner-seed] ${label}: present (${latest.id})`); return String(latest.id); }
  const w = (await records("record_write", { row: { ...row, input_refs: [] }, writer: OWNER, role: OWNER })) as Row;
  console.log(`[walk-owner-seed] ${label}: wrote ${w.id ?? JSON.stringify(w).slice(0, 80)}`);
  return typeof w.id === "string" ? w.id : undefined;
}

async function ensureAbsent(row: Row, where: Row, label: string): Promise<string | undefined> {
  const latest = (await read(row.shape as string, where)).at(-1);
  if (latest) { console.log(`[walk-owner-seed] ${label}: kept (${latest.id})`); return String(latest.id); }
  return ensure(row, where, label);
}

async function ensureReplacing(row: Row, where: Row, priors: Row[], label: string): Promise<string | undefined> {
  const latest = (await read(row.shape as string, where)).at(-1);
  const was = (p: Row) => latest !== undefined && Object.keys(p).every((k) => JSON.stringify(latest[k]) === JSON.stringify(p[k]));
  if (latest && !priors.some(was)) { console.log(`[walk-owner-seed] ${label}: kept (${latest.id})`); return String(latest.id); }
  return ensure(row, where, label);
}

const JSON_ONLY = "Reply with only the JSON object: no prose, no code fence.";
const USES = { type: "array", items: { type: "string", "x-shown": "drop" } };
const USES_WORDS = "uses lists the id of each row you were shown that this relies on, and only those: each row's own top-level id, never an id written inside one of its fields, nor a row named only in not_shown_whole or named_not_shown, nor a row a read returned that does not name one of your inputs. An id that names no row you were shown is left out and passes no credit.";
const DIFF_CUT_WORDS = "the gitDiff row's own truncated is true (the one beside its diff, not one inside its typecheck, check or suite), because then you were not shown the whole change; a truncated inside a run says only that the run's output was cut at its bound, and decides nothing by itself";

function buildSchemas(): Row[] {
  const requestBase: Row = {
    target: "request",
    description: `Choose the next single call pointer ({type, ...}) from reads shape_inputs to advance what is asked — or inspect and adapt after a failure, outcome with r=0, or mismatch — or {"none": "<why>"} when no further call is needed. ${USES_WORDS} ${JSON_ONLY}`,
    context_budget: 65536, reads_budget: 16384,
    rank_context: true,
    schema: {
      type: "object",
      anyOf: [{ required: ["pointer"] }, { required: ["none"] }],
      properties: {
        why: { type: "string", description: "Brief 1-sentence reason for this step." },
        pointer: {
          type: "object",
          required: ["type"],
          properties: { type: { type: "string", minLength: 1 } },
          additionalProperties: true,
        },
        none: { type: "string", minLength: 1 },
        uses: USES,
      },
    },
    inputs: [{ shape: "world_changed", ask: true }],
    context: [
      { shape: "gitWorktree", latest_by: "repo", keep: true },
      { shape: "uiViewState", latest_by: "region", keep: true },
      { shape: "gitDiff", latest_by: "repo", keep: true },
      { shape: "request", keep: true },
      { answers_a_call: true, keep: true },
      { shape: "repository", latest_by: "repo", keep: true },
      { shape: "substrateCondition", latest_by: "writer" },
      "answer", "outcome", "land_verdict", "hop", "failure",
    ],
    keep_share: 0.75,
    reads: [{ type: "shapeDescriptions", declared: true }, { type: "conceptSearch", optional: true, query: { "x-inputs": ["what", "summary", "signature", "claim"], optional: true }, limit: 6 }],
  };

  const landBase: Row = {
    target: "land_verdict",
    description: `Whether the change in gitDiff does what world_changed asks, correctly and completely: r is 1 when it does, 0 when not, 0 when ${DIFF_CUT_WORDS}, 0 when typecheck ran and did not pass, and 0 when suite ran and failed (suite.passed false). Copy repo, tree and typecheck_ran (typecheck.ran) from gitDiff. why says what decided it. ${USES_WORDS} ${JSON_ONLY}`,
    schema: {
      type: "object", required: ["repo", "tree", "typecheck_ran", "r", "why"],
      properties: {
        repo: { type: "string", minLength: 1 },
        tree: { type: "string", pattern: "^[0-9a-f]{40}$" },
        typecheck_ran: { type: "boolean" },
        r: { enum: [0, 1] }, why: { type: "string", minLength: 1 }, uses: USES,
      },
    },
    inputs: ["world_changed", { shape: "gitDiff", latest_by: "shape", where: { role: "walk" } }],
  };

  return [
    {
      target: "answer",
      description: `Answer what world_changed asks from the shown episode impulses. Report only observed results and cite used row ids. ${USES_WORDS} ${JSON_ONLY}`,
      schema: {
        type: "object", required: ["text"],
        properties: {
          text: { type: "string", minLength: 1 }, uses: USES,
          next_act: { type: "object", required: ["tool", "target"], description: "Optional promise of the next call toward an uncompleted ask.", properties: { tool: { type: "string", minLength: 1 }, target: { type: "string", minLength: 1 } } },
        },
      },
      inputs: ["world_changed"],
      context: [{ answers_a_call: true, keep: true }, "answer", "outcome", "hop", "failure"],
      keep_share: 0.5,
      rank_context: true,
    },
    requestBase,
    { ...requestBase, variant: "gap", inputs: [{ shape: "gap", latest_by: "gap_id" }] },
    landBase,
    {
      ...landBase, variant: "gap",
      inputs: [{ shape: "gap", latest_by: "gap_id" }, { shape: "gitDiff", latest_by: "shape", where: { role: "walk" } }],
      description: `Whether gitDiff fixes the gap's failing check without touching unrelated code: r is 0 when ${DIFF_CUT_WORDS}, typecheck failed, suite ran and failed (suite.passed false), or check did not pass. Copy repo, tree, typecheck_ran from gitDiff. ${USES_WORDS} ${JSON_ONLY}`,
    },
    {
      target: "shape_schema",
      variant: "open",
      description: `For an open topology_expansion gap, coin ONE focused non-constitutional shape_schema (target, description, inputs, schema, and optional supersedes) capturing the recurring parameter coordinate that separates the gap's contrast.positive traces from its contrast.negative or misfiring traces. Rules: (1) Set inputs to [<input_shape>] (never set ask: true). (2) Define 1-2 flat optional scalar properties in schema.properties (do not put extracted properties in schema.required). (3) In description, state the structural condition under which this shape is realized in the input, instruct interpolation to copy literal values verbatim from the input without guessing or substituting values from other contexts, and leave this shape unemitted when that condition is absent. (4) When splitting an ambiguous existing coined shape named in the gap, set supersedes to that shape's target name. ${USES_WORDS} ${JSON_ONLY}`,
      schema: {
        type: "object",
        "x-non-constitutional-target": true,
        required: ["target", "description", "schema", "inputs"],
        properties: {
          target: { type: "string", pattern: "^[a-z][a-z0-9_]{2,63}$" },
          description: { type: "string", minLength: 1 },
          schema: { type: "object" },
          inputs: { type: "array", minItems: 1, maxItems: 1 },
          context: { type: "array" },
          supersedes: { type: "string", pattern: "^[a-z][a-z0-9_]{2,63}$" },
          uses: USES,
        },
      },
      inputs: [{ shape: "gap", latest_by: "gap_id", where: { status: "open", category: "topology_expansion" } }],
      context: [
        { shape: "shape_schema", latest_by: "target" },
        "activity_template",
        { shape: "failure", where: { refused: "schema" } },
      ],
      keep_share: 0.25,
      reads: [{ type: "shapeDescriptions", declared: true }],
    },
  ];
}

const repositoryRows = (inventory: unknown): Row[] => {
  const inv = inventory as { vessels?: unknown; branch_default?: unknown } | null;
  const fallback = typeof inv?.branch_default === "string" && inv.branch_default !== "" ? inv.branch_default : undefined;
  const by = new Map<string, Row[]>();
  for (const u of Array.isArray(inv?.vessels) ? (inv.vessels as Row[]) : []) {
    if (typeof u?.repo !== "string" || u.repo === "" || typeof u.unit !== "string") continue;
    by.set(u.repo, [...(by.get(u.repo) ?? []), u]);
  }
  return [...by.entries()].sort(([x], [y]) => x.localeCompare(y)).map(([repo, us]): Row => {
    const b = us.map((u) => u.branch).find((x) => typeof x === "string" && x !== "") ?? fallback;
    return {
      shape: "repository", repo,
      units: us.map((u) => String(u.unit)).sort(),
      roles: [...new Set(us.map((u) => String(u.role ?? "")).filter((r) => r !== ""))].sort(),
    retired: us.every((u) => u.retired === true),
      ...(b === undefined ? {} : { branch: b }),
    };
  });
};

async function seedLeafRhythm(callShape: string, everyRows: number, everyMs?: number): Promise<void> {
  await ensure({ shape: "rhythm", target: callShape, every_rows: everyRows, ...(everyMs !== undefined ? { every_ms: everyMs } : {}), weight: 8 }, { target: callShape }, `rhythm ${callShape}`);
}

async function seedPolicyOnce(): Promise<void> {
  const mark = async (what: string): Promise<void> => {
    const m = (await records("record_write", { row: { shape: "owner_seeded", what, input_refs: [] }, writer: OWNER, role: OWNER })) as Row;
    if (m.resolved === false || m.failure !== undefined) console.log(`[walk-owner-seed] ${what}: marker not stored`);
  };
  try {
    if ((await read("owner_seeded", { what: "denied_models" })).length === 0) {
      const got = (await records("llmModelPolicy", {})) as Row;
      const body = (got.body ?? (got.content as Row | undefined)?.body ?? got) as Row;
      if (got?.resolved !== false) {
        if (body?.denied_models !== undefined && body?.denied_models !== null) await mark("denied_models");
        else if (((await records("llmModelPolicy_write", { denied_models: [":free"] })) as Row).resolved !== false) await mark("denied_models");
      }
    }
  } catch (e) { console.log(`[walk-owner-seed] model denial: not set (${String((e as Error)?.message ?? e).slice(0, 120)})`); }

  const SOTA_FALLBACK = ["google/gemini-3.8-flash", "z-ai/glm-5.3", "qwen/qwen3.8-flash", "google/gemini-4-hydrogen", "deepseek/deepseek-v4-pro-0813", "qwen/qwen4-max"];
  try {
    if ((await read("owner_seeded", { what: "fallback_order_sota_v1" })).length === 0) {
      const got = (await records("llmModelPolicy", {})) as Row;
      const body = (got.body ?? (got.content as Row | undefined)?.body ?? got) as Row;
      if (got?.resolved !== false && Array.isArray(body?.fallback_order)) {
        const cur = body.fallback_order.filter((m): m is string => typeof m === "string");
        if (!cur.includes("google/gemini-3.8-flash") || !cur.includes("z-ai/glm-5.3")) {
          const next = [...SOTA_FALLBACK, ...cur.filter((m) => !SOTA_FALLBACK.includes(m) && !m.includes(":free"))];
          if (((await records("llmModelPolicy_write", { fallback_order: next })) as Row).resolved !== false) await mark("fallback_order_sota_v1");
        } else await mark("fallback_order_sota_v1");
      }
    }
  } catch (e) { console.log(`[walk-owner-seed] fallback_order: not refreshed (${String((e as Error)?.message ?? e).slice(0, 120)})`); }
}

async function main(): Promise<void> {
  if (!KEY) throw new Error("METABOB_API_KEY is not set: the node key comes from /etc/substrate/env");
  for (const deadline = Date.now() + READY_WAIT_MS; ; ) {
    try { await read("arm"); break; } catch (e) {
      const msg = String((e as Error)?.message ?? e);
      if ((!/ 404: /.test(msg) && !/ECONNREFUSED|Unable to connect|ConnectionRefused|fetch failed/i.test(msg)) || Date.now() > deadline) throw e;
      console.log(`[walk-owner-seed] records not reachable yet; retrying (${msg.split("\n")[0].slice(0, 120)})`);
      await Bun.sleep(READY_RETRY_MS);
    }
  }
  for (const model of CHANNEL_MODELS) {
    const existing = await read("channel");
    const planned = planChannelWrites(existing, [model], CHANNEL_MAX_TOKENS).filter((w) => w.row.retired !== true);
    if (planned.length === 0) { console.log(`[walk-owner-seed] channel ${model}: present (${latestChannelsByKey(existing).get(model)?.id ?? ""})`); continue; }
    for (const { row, label } of planned) {
      const w = (await records("record_write", { row: { ...row, input_refs: [] }, writer: OWNER, role: OWNER })) as Row;
      console.log(`[walk-owner-seed] ${label}: wrote ${w.id ?? JSON.stringify(w).slice(0, 80)}`);
    }
  }
  for (const { row, label } of planChannelWrites(await read("channel"), CHANNEL_MODELS, CHANNEL_MAX_TOKENS)) {
    const w = (await records("record_write", { row: { ...row, input_refs: [] }, writer: OWNER, role: OWNER })) as Row;
    console.log(`[walk-owner-seed] ${label}: wrote ${w.id ?? JSON.stringify(w).slice(0, 80)}`);
  }
  for (const s of buildSchemas()) {
    const variant = String(s.variant ?? "");
    await ensure({ shape: "shape_schema", ...s, variant }, { target: s.target, variant }, `shape_schema ${s.target}${variant ? `/${variant}` : ""}`);
  }
  const latestSchema = new Map<string, Row>();
  for (const r of await read("shape_schema")) if (r.role === undefined || r.role === OWNER) latestSchema.set(`${String(r.target)}|${String(r.variant ?? "")}`, r);
  for (const [target, variant] of [
    ["activity_template", ""], ["activity_template", "gap"], ["attempt_explanation", ""], ["attempt_explanation", "gap"],
    ["outcome", ""], ["due", ""], ["change_wanted", ""], ["change_wanted", "gap"], ["change_wanted", "unscoped"],
  ] as const) {
    const prev = latestSchema.get(`${target}|${variant}`), inp = prev?.inputs as Array<{ shape?: unknown }> | undefined;
    if (prev && prev.retired !== true && !(Array.isArray(inp) && inp[0]?.shape === "owner_template_seed")) {
      const w = (await records("record_write", { row: { shape: "shape_schema", target, variant, retired: true, description: "Retired bootstrap schema.", schema: { type: "object" }, inputs: [{ shape: "owner_template_seed" }], input_refs: [] }, writer: OWNER, role: OWNER })) as Row;
      console.log(`[walk-owner-seed] retire shape_schema ${target}${variant ? `/${variant}` : ""}: wrote ${w.id ?? ""}`);
    }
  }
  const latestReq = new Map<string, Row>();
  for (const r of await read("requires")) if ((r.role === undefined || r.role === OWNER) && typeof r.for === "string" && typeof r.needs === "string") latestReq.set(`${r.for}|${r.needs}`, r);
  for (const [, r] of latestReq) if (r.retired !== true) await ensure({ shape: "requires", for: r.for, needs: r.needs, retired: true }, { for: r.for, needs: r.needs }, `retire requires ${r.for} ${r.needs}`);
  const latestRhyTpl = new Map<string, Row>();
  for (const r of await read("rhythm")) if ((r.role === undefined || r.role === OWNER) && typeof r.template === "string") latestRhyTpl.set(r.template, r);
  for (const [tpl, r] of latestRhyTpl) if (r.retired !== true) await ensure({ shape: "rhythm", template: tpl, retired: true }, { template: tpl }, `retire rhythm template ${tpl}`);
  for (const t of await read("activity_template")) if ((t.role === undefined || t.role === OWNER) && t.retired !== true) await ensure({ shape: "activity_template", sig: t.sig, calls: t.calls, retired: true }, undefined, `retire owner activity_template ${t.id ?? ""}`);

  const stallRule = (await read("stall_rule", {})).at(-1);
  if (typeof stallRule?.ends_after === "number" && typeof stallRule?.slice_hops === "number" && stallRule?.max_concurrent === 3) {
    console.log(`[walk-owner-seed] stall_rule: kept (${stallRule.id})`);
  } else {
    await ensure({ shape: "stall_rule", after_rows: stallRule?.after_rows ?? SWEEP_ROWS, ends_after: typeof stallRule?.ends_after === "number" ? stallRule.ends_after : 3, slice_hops: typeof stallRule?.slice_hops === "number" ? stallRule.slice_hops : 8, max_concurrent: 3, ...(typeof stallRule?.no_path_weight === "number" ? { no_path_weight: stallRule.no_path_weight } : {}) }, {}, "stall_rule");
  }
  await ensure({ shape: "rhythm", target: "stall", every_ms: 900_000, max_hops_without_progress: 24 }, { target: "stall" }, "rhythm stall");
  await ensure({ shape: "failure_rule", target: "walk_failure", min_count: 3, min_roots: 1, window_rows: 2000, quiet_rows: 2000, write: true }, { target: "walk_failure" }, "failure_rule walk_failure");
  await ensureReplacing({ shape: "suite_bound", suite_step_ms: 600_000 }, { role: OWNER }, [{ shape: "suite_bound", suite_step_ms: 330_000, repo: undefined }], "suite_bound");

  await seedLeafRhythm("walk_trees_reclaim", SWEEP_ROWS);
  await seedLeafRhythm("walk_failure_detect", 60);
  await seedLeafRhythm("trace_compile", 15);
  await seedLeafRhythm("posterior_drift_check", 15);
  await seedLeafRhythm("target_watch", 40, 60_000);
  await seedLeafRhythm("surface_watch", 40, 60_000);
  await seedLeafRhythm("condition_observe", 40, 60_000);

  await ensureAbsent({ shape: "arm", vessel_id: "walk-vessel", arm: "treated", as_of_seq: MAX_SEQ }, { vessel_id: "walk-vessel" }, "arm walk-vessel");
  await ensure({ shape: "shape_description", of: "gap", written_by_role: "detector", words: ["summary"], description: "A check a detector made failed (gap_id, status open|closed, category, severity, summary, repo, meta)." }, { of: "gap" }, "shape_description gap");
  await ensure({ shape: "shape_description", of: "substrateCondition", written_by_role: "detector", words: ["condition_digest"], description: "Ambient condition facets across idle, maintenance, exploration, reflection, and learning regimes (condition_digest, idle, maintenance, exploration, reflection, learning)." }, { of: "substrateCondition" }, "shape_description substrateCondition");
  for (const d of [
    { of: "world_changed", words: ["what"], description: "Something a person or the owner asked for (what)." },
    { of: "answer", words: ["text"], description: "The walk's answer to a request (text)." },
    { of: "outcome", words: ["r"], description: "A grade of how a request went: r is 1 when reached, 0 when not." },
  ]) await ensure({ shape: "shape_description", ...d }, { of: d.of }, `shape_description ${d.of}`);

  await ensure({ shape: "credits", target: "gap", by_call: "git_land", test_categories: ["failing_test", "typecheck_error"], test_reasons: ["named_tests_pass", "named_tests_absent", "suite_passes_again", "testgate_budget_recovered"] }, { target: "gap" }, "credits gap");
  await ensure({ shape: "credits", target: "selection", w_person: 1, w_lapse: 1, w_close: 1, gamma: 0.7, depth: 12, w_check: 0.5, w_use_win: 0.2, promise_window: 6, prior_count: 4, surprise_threshold: 1.5, surprise_decay: 0.5, durability_window_s: 3600 }, { target: "selection" }, "credits selection");
  await ensure({ shape: "credits", target: "root", half_life_s: 86400, unreached_after_s: 86400 }, { target: "root" }, "credits root");
  await ensure({ shape: "credits", target: "activity_template", offer_at: 2 }, { target: "activity_template" }, "credits activity_template");
  await ensure({ shape: "credits", target: "stability", window_s: 0 }, { target: "stability" }, "credits stability");
  await ensureAbsent({ shape: "prior", default: true, alpha0: 1, beta0: 1 }, { default: true }, "prior default");
  await ensure({ shape: "hold_fact", reason_prefix: "needs_localization", fact: { localized: false }, description: "Read needs_localization holds as facts (localized false)." }, { reason_prefix: "needs_localization" }, "hold_fact needs_localization");
  await ensure({ shape: "wait_bound", within_ms: 900_000 }, {}, "wait_bound");

  const inventoryFile = Bun.file(new URL("./vessels.inventory.json", import.meta.url));
  if (await inventoryFile.exists()) {
    const repos = repositoryRows(await inventoryFile.json());
    if (repos.length === 0) console.log("[walk-owner-seed] vessels.inventory.json names no repository: no repository rows");
    for (const r of repos) await ensure(r, { repo: r.repo }, `repository ${r.repo}`);
    if (repos.length > 0) {
      const named = new Set(repos.map((r) => r.repo));
      const latest = new Map<string, Row>();
      for (const r of await read("repository")) if (typeof r.repo === "string") latest.set(r.repo, r);
      for (const [repo, r] of latest) {
        if (named.has(repo) || r.retired === true) continue;
        await ensure({ shape: "repository", repo, units: [], roles: [], retired: true }, { repo }, `repository ${repo} (no longer in the inventory)`);
      }
    }
  } else console.log("[walk-owner-seed] no vessels.inventory.json beside this script: no repository rows");

  await seedPolicyOnce();
  console.log("[walk-owner-seed] owner rows in place");
}

if (import.meta.main) await main();
