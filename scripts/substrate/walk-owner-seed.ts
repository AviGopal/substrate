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
const WHO_ANSWERS = "You are one step of the walk. Batch 1 to 6 calls in calls ([{shape, pointer}]) from reads shape_inputs, chaining earlier outputs with {{ calls.0.output.<field> }} (e.g. git_worktree + fs_read using {{ calls.0.output.cwd }}/..., or fs_edit + fs_write + bounded_shell + git_commit + git_diff; reuse an existing gitWorktree row's exact cwd unless clone_behind, then pass from_cwd to git_worktree; never guess /workspace/git/walk-trees/<repo> without its suffix, and never put git_land in the same batch as fs_edit/fs_write/git_commit because git_land requires land_verdict r:1 on gitDiff first); while a needed tool has not succeeded, saying you cannot act is false.";
const ROUTE_WORDS = "Choose the next calls that advance the ask, unless a failure or refused row names something to read or fix first; then read or fix exactly that.";
const DIFF_CUT_WORDS = "the gitDiff row's own truncated is true (the one beside its diff, not one inside its typecheck, check or suite), because then you were not shown the whole change; a truncated inside a run says only that the run's output was cut at its bound, and decides nothing by itself";

function buildSchemas(): Row[] {
  const requestBase: Row = {
    target: "request",
    description: `${WHO_ANSWERS} ${ROUTE_WORDS} Plan the next 1 to 6 calls toward what is asked in calls ([{shape, pointer}]), or {"none": "<why>"} if done. Every call's shape must be in reads shape_inputs and its pointer must fill required fields. An ask that changes code is done only when a hop shows git_land ended. For an open gap, reuse an existing gitWorktree row's exact cwd from context (or clone its repo first with git_worktree and chain {{ calls.0.output.cwd }}/...), never a repos/ or unsuffixed walk-trees/<repo> path; end code-change batches at git_diff (git_land chains automatically after land_verdict r:1); edit where meta.edit_site or meta.sources names, never the check's test file (for operational gaps with no test file, add or update a [MUST-FAIL] *.test.* alongside source edits). Call conceptSearch before non-trivial edits when priors are missing: treat docSection, vessel_construction_pattern and impulse_activity_pattern as required idioms and rejected_approach as forbidden. ${USES_WORDS} ${JSON_ONLY}`,
    context_budget: 163840, reads_budget: 16384,
    rank_context: true,
    schema: {
      type: "object",
      anyOf: [{ required: ["calls"] }, { required: ["none"] }],
      properties: {
        calls: {
          type: "array", minItems: 1, maxItems: 6,
          items: { type: "object", required: ["shape", "pointer"], properties: { shape: { type: "string", "x-shape-in": { read: "shapeDescriptions", keys_of: "content.shape_inputs" } }, pointer: { type: "object" } } },
        },
        none: { type: "string", minLength: 1 },
        uses: USES,
      },
    },
    inputs: [{ shape: "world_changed", ask: true }],
    context: [
      { shape: "gitWorktree", latest_by: "repo", keep: true },
      { shape: "change_wanted", latest_by: "repo", keep: true },
      { shape: "gitDiff", latest_by: "shape", where: { role: "walk" }, whole: true, keep: true, covers: { shape: "hop", on: "call_id" } },
      { shape: "land_verdict", latest_by: "tree", where: { role: "described" }, keep: true },
      { shape: "gitCommitResult", latest_by: "shape", keep: true },
      { shape: "gitStatus", latest_by: "shape", keep: true, covers: { shape: "hop", on: "call_id" } },
      { shape: "fileEditResult", latest_by: "path", keep: true },
      { shape: "fileWriteResult", latest_by: "path", keep: true },
      { shape: "failure", where: { call: "fs_edit" }, latest_by: "path", whole: true, keep: true },
      { shape: "targetDescriptor", latest_by: "target", keep: true, covers: { shape: "hop", on: "call_id" } },
      { shape: "probeObservation", latest_by: "target", keep: true, covers: { shape: "hop", on: "call_id" } },
      { shape: "boundShape", latest_by: "target", keep: true },
      { shape: "capabilityObservation", latest_by: "served", keep: true },
      { shape: "uiViewState", latest_by: "region", keep: true },
      { shape: "boundedShellResult", latest_by: "call_id", keep: true, covers: { shape: "hop", on: "call_id" } },
      { shape: "fileContent", whole: true, latest_by: "path", keep: true, covers: { shape: "hop", on: "call_id" } },
      "hop", "answer", "outcome", "failure",
      { shape: "walkTreesReclaim", latest_by: "shape", keep: true },
      { shape: "posteriorDriftReport", latest_by: "shape", keep: true },
      { shape: "infra_window", latest_by: "window_id" },
    ],
    keep_share: 0.75,
    reads: [{ type: "shapeDescriptions", declared: true }, { type: "record_read", shape: "gap", latest_by: "gap_id" }, { type: "conceptSearch", optional: true, query: { "x-inputs": ["what", "summary", "signature", "claim"], optional: true }, limit: 6 }],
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
      description: `${WHO_ANSWERS} ${ROUTE_WORDS} Answer what world_changed asks. An ask that changes something is done only when a hop shows git_land ended; until then say what you will do next, never that it was done. ${USES_WORDS} ${JSON_ONLY}`,
      schema: {
        type: "object", required: ["text"],
        properties: {
          text: { type: "string", minLength: 1 }, uses: USES,
          next_act: { type: "object", required: ["tool", "target"], description: "Optional promise of the next call toward an unlanded change; graded by what happens next.", properties: { tool: { type: "string", minLength: 1 }, target: { type: "string", minLength: 1 } } },
        },
      },
      inputs: ["world_changed"],
      context: [{ shape: "hop", join: { on: "call_id", take: ["pointer_type"] } }, { shape: "fileContent", whole: true, latest_by: "path", covers: { shape: "hop", on: "call_id" } }, { shape: "failure", where: { kind: "skip" }, latest_by: "request_ref", keep: true }],
      keep_share: 0.25,
    },
    {
      target: "outcome",
      evidence: [{ shape: "answer", deferred_by: "next_act" }],
      description: `Grade how the world_changed request went. If reads lists a lapsed due row for this request, r is 0 with that due id in evidence_refs. Else grade the answer: r is 1 when correct and complete, 0 when not or when claiming a change with no ended git_land hop. event_ref is the world_changed id. ${JSON_ONLY}`,
      schema: { type: "object", required: ["event_ref", "r", "evidence_refs"], properties: { event_ref: { type: "string", minLength: 1 }, r: { enum: [0, 1] }, evidence_refs: { type: "array", minItems: 1, items: { type: "string", "x-shown": true } } } },
      inputs: ["world_changed"],
      context: ["answer", "due", { shape: "hop", where: { phase: "ended", kind: ["call", "run"] }, join: { on: "call_id", take: ["pointer_type"] } }, { shape: "failure", where: { refused: "schema" } }],
      keep_share: 0.25,
      reads: [{ type: "record_lapsed", deadline_shape: "due", answer_shape: "answer", asks: { "x-inputs": true } }],
    },
    requestBase,
    { ...requestBase, variant: "gap", inputs: ["gap"] },
    {
      target: "due",
      description: `Deadline duration in ms (within_ms: 60000 to 86400000) for the person to see and grade the result; at may be 0 (records sets at from its clock). ${JSON_ONLY}`,
      schema: { type: "object", required: ["at"], properties: { at: { type: "number" }, within_ms: { type: "number", minimum: 60000, maximum: 86400000 } } },
      inputs: ["world_changed"],
      context: [{ shape: "outcome", latest_by: "role", keep: true }, { shape: "answer", latest_by: "shape", keep: true }, { shape: "failure", where: { kind: "skip" }, latest_by: "request_ref" }, { shape: "hop", where: { phase: "ended", kind: ["call", "run"] }, join: { on: "call_id", take: ["pointer_type"] } }],
      keep_share: 0.25,
      reads: [{ type: "record_read", shape: "outcome", where: { role: "person" } }, { type: "record_lapsed", deadline_shape: "due", answer_shape: "answer", asks: { "x-inputs": true } }],
    },
    landBase,
    {
      ...landBase, variant: "gap",
      inputs: [{ shape: "gap", latest_by: "gap_id" }, { shape: "gitDiff", latest_by: "shape", where: { role: "walk" } }],
      description: `Whether gitDiff fixes the gap's failing check without touching unrelated code: r is 0 when ${DIFF_CUT_WORDS}, typecheck failed, suite ran and failed (suite.passed false), or check did not pass. Copy repo, tree, typecheck_ran from gitDiff. ${USES_WORDS} ${JSON_ONLY}`,
    },
    {
      // Minimal unoffered stub (A5): deterministic trace_compile replaces LLM template drafting.
      target: "activity_template",
      description: `Owner-seeded activity template schema (compiled deterministically by trace_compile). ${JSON_ONLY}`,
      schema: { type: "object", required: ["sig", "calls"], properties: { sig: { type: "object", required: ["in", "out"], properties: { in: { type: "array", items: { type: "string" } }, out: { type: "array", items: { type: "string" } } } }, calls: { type: "array", minItems: 1, items: { type: "object", required: ["shape"], properties: { shape: { type: "string" }, pointer: { type: "object" } } } } } },
      inputs: [{ shape: "owner_template_seed" }],
    },
    {
      target: "change_wanted",
      description: `Whether world_changed asks for a change to files in a repository (wanted true) or not (wanted false). repo is the repository row's repo it is about, or super when it is about the super-repo itself (its scripts, docs or configuration); a change wanted with no repo opens no clone. ${JSON_ONLY}`,
      schema: { type: "object", required: ["wanted"], properties: { wanted: { type: "boolean" }, what: { type: "string" }, repo: { type: ["string", "null"] } }, if: { properties: { wanted: { const: true } }, required: ["wanted"] }, then: { required: ["repo"], properties: { repo: { type: "string", minLength: 1 } } } },
      inputs: ["world_changed"],
      context: [{ shape: "repository", latest_by: "repo" }, { shape: "failure", where: { refused: "schema" } }],
    },
    {
      target: "change_wanted", variant: "gap",
      description: `Where the change for an unlocalized gap (localized false) belongs, from codeSearchResult and call answers: wanted true with repo and edit_site (repos/<repo>/..., never the test file) and evidence_refs; or wanted false with why. why is at most ${WHY_MAX} characters. ${USES_WORDS} ${JSON_ONLY}`,
      schema: { type: "object", required: ["wanted", "evidence_refs"], properties: { wanted: { type: "boolean" }, repo: { type: ["string", "null"] }, edit_site: { type: "string", pattern: "^repos/[^/]+/.+" }, why: { type: "string", minLength: 1, maxLength: WHY_MAX }, evidence_refs: { type: "array", minItems: 1, items: { type: "string", "x-shown": true } }, uses: USES }, if: { properties: { wanted: { const: true } }, required: ["wanted"] }, then: { required: ["repo", "edit_site"], properties: { repo: { type: "string", minLength: 1 } } }, else: { required: ["why"] } },
      inputs: [{ shape: "gap", latest_by: "gap_id", where: { localized: false } }, { shape: "codeSearchResult", latest_by: "shape" }],
      context: ["hop", { shape: "fileContent", whole: true, latest_by: "path", keep: true }, { shape: "change_wanted", keep: true }, { shape: "land_verdict", latest_by: "tree", where: { r: 0, role: "described" }, keep: true }, { shape: "failure", where: { refused: "schema" } }],
      keep_share: 0.25,
    },
    {
      target: "change_wanted", variant: "unscoped",
      description: `For an open gap naming no repo, judge from the gap, repository rows, and call answers whether fixing it wants a repository change (wanted true, repo from repository rows or super, what) or not (wanted false, why). a change wanted with no repo opens no clone. why is at most ${WHY_MAX} characters. ${USES_WORDS} ${JSON_ONLY}`,
      schema: { type: "object", required: ["wanted"], properties: { wanted: { type: "boolean" }, what: { type: "string" }, repo: { type: ["string", "null"] }, why: { type: "string", minLength: 1, maxLength: WHY_MAX }, uses: USES }, if: { properties: { wanted: { const: true } }, required: ["wanted"] }, then: { required: ["repo"], properties: { repo: { type: "string", minLength: 1 } } }, else: { required: ["why"] } },
      inputs: [{ shape: "gap", latest_by: "gap_id", where: { status: "open", repo: null } }],
      context: [{ shape: "repository", latest_by: "repo", keep: true }, { shape: "fileContent", whole: true, latest_by: "path", keep: true }, { shape: "change_wanted", keep: true }, { shape: "failure", where: { refused: "schema" } }],
      keep_share: 0.25, rank_context: true, context_budget: 98304,
    },
    {
      target: "shape_schema", variant: "open",
      description: `For an open topology_expansion gap, propose a novel non-constitutional intermediate data shape (target, description, schema, inputs, optional context). Never name a constitutional shape or declare ask: true. ${USES_WORDS} ${JSON_ONLY}`,
      schema: { type: "object", "x-non-constitutional-target": true, required: ["target", "description", "schema", "inputs"], properties: { target: { type: "string", minLength: 1 }, variant: { type: "string" }, description: { type: "string", minLength: 1 }, schema: { type: "object" }, inputs: { type: "array", minItems: 1 }, context: { type: "array" }, uses: USES } },
      inputs: [{ shape: "gap", latest_by: "gap_id", where: { status: "open", category: "topology_expansion" } }],
      context: [{ shape: "shape_schema", latest_by: "target" }, { shape: "failure", where: { refused: "schema" } }],
      keep_share: 0.25, reads: [{ type: "shapeDescriptions", declared: true }],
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

async function seedStanding(callShape: string, outShape: string, everyRows: number): Promise<void> {
  const id = await ensure({ shape: "activity_template", sig: { in: [], out: [outShape] }, calls: [{ shape: callShape, pointer: {} }] }, undefined, `activity_template ${callShape}`);
  if (id === undefined) throw new Error(`activity_template ${callShape}: no id, rhythm not written`);
  await ensure({ shape: "rhythm", template: id, every_rows: everyRows, weight: 8 }, { template: id }, `rhythm ${callShape}`);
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
  for (const [target, variant] of [["activity_template", "gap"], ["attempt_explanation", ""], ["attempt_explanation", "gap"]] as const) {
    const prev = latestSchema.get(`${target}|${variant}`), inp = prev?.inputs as Array<{ shape?: unknown }> | undefined;
    if (prev && !(Array.isArray(inp) && inp[0]?.shape === "owner_template_seed")) {
      const w = (await records("record_write", { row: { shape: "shape_schema", target, variant, description: "Retired Gen-1 schema.", schema: { type: "object" }, inputs: [{ shape: "owner_template_seed" }], input_refs: [] }, writer: OWNER, role: OWNER })) as Row;
      console.log(`[walk-owner-seed] retire shape_schema ${target}${variant ? `/${variant}` : ""}: wrote ${w.id ?? ""}`);
    }
  }
  await ensure({ shape: "requires", for: "git_worktree", needs: "change_wanted", where: { wanted: true, repo: { "x-pointer": "repo" } } }, { for: "git_worktree", needs: "change_wanted" }, "requires git_worktree change_wanted");
  await ensure({ shape: "requires", for: "git_worktree", needs: "gap", where: { status: "open", repo: { "x-pointer": "repo" } }, latest_by: "gap_id" }, { for: "git_worktree", needs: "gap" }, "requires git_worktree gap");
  const keepReq = new Set(["git_worktree|change_wanted", "git_worktree|gap"]), latestReq = new Map<string, Row>();
  for (const r of await read("requires")) if ((r.role === undefined || r.role === OWNER) && typeof r.for === "string" && typeof r.needs === "string") latestReq.set(`${r.for}|${r.needs}`, r);
  for (const [k, r] of latestReq) if (!keepReq.has(k) && r.retired !== true && (["walk_trees_reclaim|gap", "gap_recheck|gitLand"].includes(k) || JSON.stringify(r.where ?? {}).includes("x-latest"))) await ensure({ shape: "requires", for: r.for, needs: r.needs, retired: true }, { for: r.for, needs: r.needs }, `retire requires ${r.for} ${r.needs}`);

  const stallRule = (await read("stall_rule", {})).at(-1);
  if (typeof stallRule?.ends_after === "number" && typeof stallRule?.slice_hops === "number" && stallRule?.max_concurrent === 3) {
    console.log(`[walk-owner-seed] stall_rule: kept (${stallRule.id})`);
  } else {
    await ensure({ shape: "stall_rule", after_rows: stallRule?.after_rows ?? SWEEP_ROWS, ends_after: typeof stallRule?.ends_after === "number" ? stallRule.ends_after : 3, slice_hops: typeof stallRule?.slice_hops === "number" ? stallRule.slice_hops : 8, max_concurrent: 3, ...(typeof stallRule?.no_path_weight === "number" ? { no_path_weight: stallRule.no_path_weight } : {}) }, {}, "stall_rule");
  }
  await ensureAbsent({ shape: "rhythm", target: "stall", every_ms: 1_800_000 }, { target: "stall" }, "rhythm stall");
  await ensure({ shape: "failure_rule", target: "walk_failure", min_count: 3, min_roots: 1, window_rows: 2000, quiet_rows: 2000, write: true }, { target: "walk_failure" }, "failure_rule walk_failure");
  await ensureReplacing({ shape: "suite_bound", suite_step_ms: 600_000 }, { role: OWNER }, [{ shape: "suite_bound", suite_step_ms: 330_000, repo: undefined }], "suite_bound");

  await seedStanding("walk_trees_reclaim", "walkTreesReclaim", SWEEP_ROWS);
  await seedStanding("walk_failure_detect", "walkFailureReport", 60);
  await seedStanding("trace_compile", "traceCompileResult", 60);
  await seedStanding("posterior_drift_check", "posteriorDriftReport", 60);
  await seedStanding("target_watch", "watchState", 40);
  await seedStanding("surface_watch", "surfaceWatchState", 40);

  await ensure({ shape: "arm", vessel_id: "walk-vessel", arm: "treated", as_of_seq: MAX_SEQ }, { vessel_id: "walk-vessel" }, "arm walk-vessel");
  await ensure({ shape: "shape_description", of: "gap", written_by_role: "detector", words: ["summary"], description: "A check a detector made failed (gap_id, status open|closed, category, severity, summary, repo, meta)." }, { of: "gap" }, "shape_description gap");
  for (const d of [
    { of: "world_changed", words: ["what"], description: "Something a person or the owner asked for (what)." },
    { of: "answer", words: ["text"], description: "The walk's answer to a request (text)." },
    { of: "outcome", words: ["r"], description: "A grade of how a request went: r is 1 when reached, 0 when not." },
  ]) await ensure({ shape: "shape_description", ...d }, { of: d.of }, `shape_description ${d.of}`);

  await ensure({ shape: "credits", target: "gap", by_call: "git_land", test_categories: ["failing_test", "typecheck_error"], test_reasons: ["named_tests_pass", "named_tests_absent", "suite_passes_again", "testgate_budget_recovered"] }, { target: "gap" }, "credits gap");
  await ensure({ shape: "credits", target: "selection", w_person: 1, w_lapse: 1, w_close: 1, gamma: 0.7, depth: 12, w_check: 0.5, w_use_win: 0.2, promise_window: 6, prior_count: 4, surprise_threshold: 1.5, surprise_decay: 0.5, durability_window_s: 3600 }, { target: "selection" }, "credits selection");
  await ensure({ shape: "credits", target: "root", half_life_s: 86400, unreached_after_s: 86400 }, { target: "root" }, "credits root");
  await ensure({ shape: "credits", target: "activity_template", offer_at: 2 }, { target: "activity_template" }, "credits activity_template");
  await ensure({ shape: "credits", target: "stability", window_s: 3600 }, { target: "stability" }, "credits stability");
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
