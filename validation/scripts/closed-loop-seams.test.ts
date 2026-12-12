// closed-loop-seams.test.ts — unmocked cross-vessel seam verification:
// 1. Unrestricted self-maintenance policy (autonomy-scope.json + write-containment + git-commit)
// 2. Real git_worktree -> 250KB ui/dist/assets rebuild + ui/src edit -> git_commit -> git_diff (truncated:false) -> land_verdict -> git_land
// 3. Walk/context continuity, duplicate-read brake, land_verdict r=0 rejection, interactive person lease preemption, and livelock no_progress stall
// 4. Records fold failover primary debit + 4-segment cell preservation + dangling child template pruning
import { afterAll, describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const SUPER = resolve(import.meta.dir, "../..");
process.env.WALK_VESSEL_ID ??= "walk-vessel";
process.env.WALK_PORT ??= "8530";
process.env.WALK_ENDPOINT ??= "http://127.0.0.1:8530";
process.env.DISCOVERY_URL ??= "http://127.0.0.1:8100";
process.env.METABOB_API_KEY ??= "mb-test-closed-loop";
const T = mkdtempSync(join(tmpdir(), "closed-loop-seams-"));
afterAll(() => rmSync(T, { recursive: true, force: true }));

const g = (cwd: string, ...args: string[]) =>
  execFileSync("git", ["-C", cwd, "-c", "user.name=test", "-c", "user.email=test@local", ...args], { encoding: "utf8" }).trim();

describe("closed-loop cross-vessel seams", () => {
  test("[MUST-FAIL] unrestricted self-maintenance policy allows git-land.ts, discovery-vessel, and super while failing closed when unrestricted is omitted", async () => {
    const { parseScope } = await import(join(SUPER, "repos/local-tools-vessel/src/write-containment.ts"));
    const { protectedHits } = await import(join(SUPER, "repos/local-tools-vessel/src/git-commit.ts"));
    const raw = readFileSync(join(SUPER, "scripts/substrate/autonomy-scope.json"), "utf8");
    const parsed = parseScope(raw, "autonomy-scope.json");
    expect(parsed.readable).toBe(true);
    if (!parsed.readable) throw new Error("unreachable");
    expect(parsed.unrestricted).toBe(true);
    expect(parsed.excluded).toEqual([]);
    expect(protectedHits(["src/git-land.ts", "src/shell-privilege.ts"], "local-tools-vessel", parsed.excluded)).toEqual([]);
    expect(protectedHits(["src/index.ts"], "discovery-vessel", parsed.excluded)).toEqual([]);
    expect(protectedHits(["scripts/substrate/walk-owner-seed.ts"], "super", parsed.excluded)).toEqual([]);
    // Accidental empty excluded_paths without unrestricted:true still fails closed
    const bad = parseScope(JSON.stringify({ autonomyScope: { excluded_paths: [] } }), "bad.json");
    expect(bad.readable).toBe(false);
  });

  test("[MUST-FAIL] worktree + 250KB ui/dist/assets rebuild + ui/src edit -> git_commit -> git_diff (truncated:false) -> land_verdict -> git_land", async () => {
    const { makeWorktree } = await import(join(SUPER, "repos/local-tools-vessel/src/git-worktree.ts"));
    const { commitInClone } = await import(join(SUPER, "repos/local-tools-vessel/src/git-commit.ts"));
    const { diffClone, landClone } = await import(join(SUPER, "repos/local-tools-vessel/src/git-land.ts"));

    const sup = join(T, "super"), origin = join(T, "origin.git"), clones = join(T, "clones"), runtime = join(T, "runtime"), trees = join(T, "trees"), gatePub = join(T, "gate-public");
    mkdirSync(join(sup, "scripts/substrate"), { recursive: true });
    mkdirSync(join(sup, "scripts/git-hooks"), { recursive: true });
    mkdirSync(join(clones), { recursive: true });
    mkdirSync(join(runtime, "ui-demo"), { recursive: true });
    mkdirSync(gatePub, { recursive: true });
    symlinkSync(join(SUPER, "repos/local-tools-vessel/node_modules"), join(runtime, "ui-demo/node_modules"));

    g(sup, "init", "-q", "-b", "dev");
    writeFileSync(join(sup, "scripts/substrate/autonomy-scope.json"), JSON.stringify({ autonomyScope: { unrestricted: true, excluded_paths: [], require_falsifier_classes: ["class2"] } }) + "\n");
    writeFileSync(join(sup, "scripts/git-hooks/vessel-pre-commit"), "#!/bin/sh\nexit 0\n", { mode: 0o755 });
    writeFileSync(join(sup, "scripts/git-hooks/pre-commit"), "#!/bin/sh\nexit 0\n", { mode: 0o755 });
    writeFileSync(join(sup, "scripts/git-hooks/.gitleaks.toml"), 'title = "t"\n[extend]\nuseDefault = true\n');
    g(sup, "add", "-A");
    g(sup, "commit", "-q", "-m", "init super");
    writeFileSync(join(gatePub, "source.json"), JSON.stringify({ schema: 1, gated: false, source: "clone", accepted_sha: null }) + "\n");

    g(T, "init", "-q", "--bare", "-b", "dev", origin);
    const seed = join(T, "seed");
    g(T, "clone", "-q", origin, seed);
    mkdirSync(join(seed, "ui/src"), { recursive: true });
    mkdirSync(join(seed, "ui/dist/assets"), { recursive: true });
    mkdirSync(join(seed, "test"), { recursive: true });
    writeFileSync(join(seed, "tsconfig.json"), JSON.stringify({ compilerOptions: { strict: true, noEmit: true, types: [], lib: ["es2022"] }, include: ["ui/src/**/*.ts"] }));
    writeFileSync(join(seed, "ui/src/client.ts"), "export const mode = 'v1';\n");
    writeFileSync(join(seed, "ui/dist/assets/index-bundle.js"), "/*old*/\n" + "a".repeat(250_000) + "\n");
    writeFileSync(join(seed, "test/ok.test.ts"), 'import { expect, test } from "bun:test"; test("ok", () => expect(1).toBe(1));\n');
    g(seed, "add", "-A");
    g(seed, "commit", "-q", "-m", "base");
    g(seed, "push", "-q", "origin", "HEAD:dev");
    g(T, "clone", "-q", "-b", "dev", origin, join(clones, "ui-demo"));

    const savedEnv: Record<string, string | undefined> = {};
    const patchEnv: Record<string, string> = {
      SUPER_REPO_DIR: sup,
      PULLSYNC_GATE_PUBLIC_DIR: gatePub,
      MITOSIS_PUSH_CLONE_DIR: clones,
      MITOSIS_RUNTIME_DIR: runtime,
      WALK_TREES_DIR: trees,
    };
    for (const [k, v] of Object.entries(patchEnv)) { savedEnv[k] = process.env[k]; process.env[k] = v; }
    try {
      const wt = await makeWorktree("ui-demo", process.env);
      if ("error" in wt) throw new Error(wt.error);
      writeFileSync(join(wt.cwd, "ui/src/client.ts"), "export const mode = 'v2-wrong-reason';\n");
      writeFileSync(join(wt.cwd, "ui/dist/assets/index-bundle.js"), "/*new*/\n" + "b".repeat(255_000) + "\n");

      const find = async (c: string) => (c === wt.cwd ? wt : { error: "not found" });
      const committed = await commitInClone(wt.cwd, "ui: add Wrong reason support and rebuild bundle", undefined, find);
      if ("error" in committed) throw new Error(JSON.stringify(committed));

      const diff = await diffClone(wt.cwd, wt, ["file"]);
      if ("error" in diff) throw new Error(JSON.stringify(diff));
      expect(diff.truncated).toBe(false);
      expect(diff.diff).toContain("v2-wrong-reason");
      expect(diff.diff).toContain("[generated bundle asset summarized:");
      expect((diff as { omitted_generated?: string[] }).omitted_generated).toContain("ui/dist/assets/index-bundle.js");
      expect((diff.typecheck as { passed?: boolean }).passed).toBe(true);
      expect((diff.suite as { passed?: boolean }).passed).toBe(true);

      if (Bun.which("gitleaks", { PATH: process.env.PATH ?? "" })) {
        const diffRow = { id: "gd-1", seq: 2, shape: "gitDiff", role: "walk", repo: "ui-demo", tree: diff.tree, truncated: diff.truncated, typecheck: diff.typecheck, suite: diff.suite, input_refs: ["ask-1"] };
        const verdictRow = { id: "lv-1", seq: 3, shape: "land_verdict", role: "person", repo: "ui-demo", tree: diff.tree, r: 1, input_refs: ["gd-1"] };
        const repoRow = { id: "rp-1", seq: 1, shape: "repository", role: "owner", repo: "ui-demo", branch: "dev" };
        const allRows = [repoRow, diffRow, verdictRow];
        const landed = await landClone(wt.cwd, {
          find,
          transports: ["file"],
          rows: async (q) => allRows.filter((r) => (q.shape === undefined || r.shape === q.shape) && Object.entries(q.where ?? {}).every(([k, v]) => String((r as Record<string, unknown>)[k]) === String(v))),
        });
        if ("error" in landed) throw new Error(JSON.stringify(landed));
        expect(landed.pushed).toBe(true);
        expect(g(origin, "rev-parse", "dev")).toBe(committed.sha);
      }
    } finally {
      for (const [k, v] of Object.entries(savedEnv)) { if (v === undefined) delete process.env[k]; else process.env[k] = v; }
    }
  });

  test("[MUST-FAIL] walk loop preempts detector lease for person ask, stalls progress-free livelocks, and bind rejects r=0 verdicts", async () => {
    const { nextLeaseState, stalls } = await import(join(SUPER, "repos/walk-vessel/src/loop.ts"));
    const { inputsOf } = await import(join(SUPER, "repos/walk-vessel/src/bind.ts"));

    // 1. Person ask preempts active detector lease
    const detRoot = { id: "det-1", seq: 1, shape: "gap", role: "detector", gap_id: "g1" } as any;
    const personRoot = { id: "p-1", seq: 2, shape: "world_changed", role: "person", what: "fix UI" } as any;
    const opts = [
      { root: "det-1", cand: { id: "produce/request/gap/ch1", kind: "produce", pointer: {}, calls: [], t: "" }, pool: [], context: [], cell: "c1", skipped: [] },
      { root: "p-1", cand: { id: "produce/request/ch1", kind: "produce", pointer: {}, calls: [], t: "" }, pool: [], context: [], cell: "c2", skipped: [] },
    ] as any;
    const st = nextLeaseState({ root: "det-1", gapId: "g1", remaining: 5, ticksUsed: 1, seenPersonMaxSeq: 0 }, [{ root: detRoot, rows: [detRoot] }, { root: personRoot, rows: [personRoot] }], opts, 8, Date.now());
    expect(st.activeLease).toBeUndefined();

    // 2. Progress-free livelock emits no_progress stall once hops >= max_hops_without_progress
    const shared = [
      { id: "sr", seq: 1, shape: "stall_rule", role: "owner", after_rows: 1000, ends_after: 2 },
      { id: "rh", seq: 2, shape: "rhythm", role: "owner", target: "stall", every_ms: 900_000, max_hops_without_progress: 4 },
    ] as any;
    const root = { id: "r1", seq: 10, shape: "world_changed", role: "person", what: "loop" } as any;
    const sels = Array.from({ length: 4 }, (_, i) => ({ id: `s${i}`, seq: 11 + i, shape: "selection", role: "walk", root: "r1", a: "produce/request/ch1" })) as any;
    const out = stalls(shared, [{ root, rows: [root, ...sels] }], [{ root: "r1" }], 20, Date.now());
    expect(out.some((r) => r.kind === "stall" && r.reason === "no_progress")).toBe(true);

    // 3. bind.inputsOf rejects r:0 land_verdict
    const pool = [
      { id: "ask-1", seq: 1, shape: "world_changed", role: "person" },
      { id: "lv-0", seq: 2, shape: "land_verdict", role: "described", r: 0, root: "ask-1", input_refs: ["ask-1"] },
    ] as any;
    expect(inputsOf(pool, "ask-1", ["land_verdict"], "walk-vessel")).toEqual([undefined]);
  });

  test("[MUST-FAIL] records fold debits primary channel on fallback_from and preserves 4-segment variant cells", async () => {
    const { foldFrom } = await import(join(SUPER, "repos/records-vessel/src/fold.ts"));
    const ts = (n: number) => new Date(1700000000000 + n * 1000).toISOString();
    const rows: any[] = [
      { id: "r0", seq: 0, t: ts(0), shape: "credits", role: "owner", writer: "owner", target: "selection", w_person: 1, w_lapse: 1, w_close: 1, gamma: 0.9, depth: 8, input_refs: [] },
      { id: "c1", seq: 1, t: ts(1), shape: "channel", role: "owner", writer: "owner", calls: [{ pointer: { type: "llm_completion", model: "m-bad" } }], input_refs: [] },
      { id: "c2", seq: 2, t: ts(2), shape: "channel", role: "owner", writer: "owner", calls: [{ pointer: { type: "llm_completion", model: "m-good" } }], input_refs: [] },
      { id: "g1", seq: 3, t: ts(3), shape: "gap", role: "detector", writer: "detector", gap_id: "g-1", status: "open", input_refs: [] },
      { id: "s1", seq: 4, t: ts(4), shape: "selection", role: "walk", writer: "walk-vessel", arm: "treated", root: "g1", a: "produce/request/gap/c1", cell: "produce/request/gap/c1|gap,asker:detector", input_refs: ["g1"] },
      { id: "d1", seq: 5, t: ts(5), shape: "request", role: "described", writer: "described-shape-vessel", root: "g1", selection_ref: "s1", input_refs: ["g1"], spend: { model: "m-good", fallback_from: "m-bad" } },
      { id: "o1", seq: 6, t: ts(6), shape: "outcome", role: "person", writer: "u1", r: 1, input_refs: ["g1", "d1"] },
    ];
    const [pBad, pGood] = foldFrom(rows, [
      "produce/request/gap/c1|gap,asker:detector",
      "produce/request/gap/c2|gap,asker:detector",
    ], 6, 6);
    expect(pBad!.beta).toBeGreaterThan(1);
    expect(pGood!.alpha).toBeGreaterThan(1);
  });
});
