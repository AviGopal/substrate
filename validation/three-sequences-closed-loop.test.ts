// three-sequences-closed-loop.test.ts — unmocked 3-sequence closed-loop proof:
// Sequence 1 (Execute & Attribute): horizon-vessel lineage + exposure input_refs -> r=1 credit & non-locking supersession
// Sequence 2 (Compound): numeric-ID traceCompile -> activity_template admission -> run/<tpl> execution with 0 Floor calls
// Sequence 3 (Evolve on r=0): gradient retention across >20 reads, rotating-read anti-stall, and provider_utility gap open/verify/close
import { afterAll, describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const SUPER = resolve(import.meta.dir, "..");
const TMP = mkdtempSync(join(tmpdir(), "three-seq-closed-loop-"));
const cleanups: Array<() => void | Promise<void>> = [];

afterAll(async () => {
  for (const fn of cleanups.reverse()) {
    try { await fn(); } catch {}
  }
  rmSync(TMP, { recursive: true, force: true });
});

function freePort(minPort = 18650): number {
  for (let p = minPort; p < minPort + 500; p++) {
    try {
      const s = Bun.serve({ port: p, fetch: () => new Response() });
      const port = s.port as number;
      s.stop(true);
      return port;
    } catch {}
  }
  const s = Bun.serve({ port: 0, fetch: () => new Response() });
  const port = s.port as number;
  s.stop(true);
  return port;
}

async function waitHealthy(port: number, proc?: ReturnType<typeof Bun.spawn>): Promise<void> {
  for (let i = 0; i < 80; i++) {
    const r = await fetch(`http://127.0.0.1:${port}/health`).catch(() => undefined);
    if (r?.ok) return;
    await Bun.sleep(25);
  }
  const err = proc?.stderr ? await new Response(proc.stderr as ReadableStream).text().catch(() => "") : "";
  throw new Error(`vessel on port ${port} did not become healthy. stderr=${err.slice(-600)}`);
}

describe("3-sequence decentralized closed loop", () => {
  test("[MUST-FAIL] Sequence 1: Execute & Attribute — causal input_refs, exposure r=1 credit, and non-locking supersession", async () => {
    const recordsPort = freePort(18700);
    const dataDir = join(TMP, "records-seq1");
    mkdirSync(dataDir, { recursive: true });
    const NODE_KEY = "node-key-seq1";
    const PERSON_KEY = "person-key-seq1";

    // Stub discovery + identity server routing record_* / posterior to real records-vessel
    const discoveryServer = Bun.serve({
      port: 0,
      fetch: async (req) => {
        const url = new URL(req.url);
        if (url.pathname === "/register") {
          return Response.json({ ok: true });
        }
        if (url.pathname === "/heartbeat") {
          return Response.json({ nextHeartbeatMs: 600000 });
        }
        if (url.pathname === "/v1/auth/resolve") {
          const body = (await req.json().catch(() => null)) as { impulse?: { pointer?: { apiKey?: string } } } | null;
          const key = body?.impulse?.pointer?.apiKey ?? "";
          if (key === PERSON_KEY) {
            return Response.json({ success: true, data: { authenticated: true, keyId: "person-1", ownerKind: "person", userId: "u-human", orgId: "org-1" } });
          }
          if (key === NODE_KEY) {
            return Response.json({ success: true, data: { authenticated: true, keyId: "node-1", ownerKind: "node", orgId: "org-1" } });
          }
          return Response.json({ success: false, data: { authenticated: false } }, { status: 401 });
        }
        if (url.pathname === "/resolve") {
          const body = (await req.json()) as { pointer?: Record<string, unknown> };
          const ptr = body?.pointer ?? {};
          if (ptr.type === "shapeProducers") {
            return Response.json({ content: { vesselIds: ["horizon-vessel"] } });
          }
          const r = await fetch(`http://127.0.0.1:${recordsPort}/v2/impulses/resolve`, {
            method: "POST",
            headers: {
              "Content-Type": "application/json",
              Authorization: req.headers.get("authorization") ?? `ApiKey ${NODE_KEY}`,
            },
            body: JSON.stringify({ impulse: { pointer: ptr } }),
          });
          const resBody = await r.json().catch(() => null);
          return Response.json({ content: resBody }, { status: r.status });
        }
        return new Response("not found", { status: 404 });
      },
    });
    cleanups.push(() => discoveryServer.stop(true));
    const discoveryUrl = `http://127.0.0.1:${discoveryServer.port}`;

    // Spawn real records-vessel
    const recordsProc = Bun.spawn([process.execPath, "src/index.ts"], {
      cwd: join(SUPER, "repos/records-vessel"),
      env: {
        PATH: process.env.PATH ?? "",
        HOME: process.env.HOME ?? "",
        NO_PROXY: "127.0.0.1,localhost",
        no_proxy: "127.0.0.1,localhost",
        RECORDS_VESSEL_ID: "records-vessel",
        RECORDS_PORT: String(recordsPort),
        RECORDS_ENDPOINT: `http://127.0.0.1:${recordsPort}`,
        RECORDS_DATA_DIR: dataDir,
        DISCOVERY_URL: discoveryUrl,
        IDENTITY_VESSEL_URL: discoveryUrl,
        METABOB_API_KEY: NODE_KEY,
      },
      stdout: "pipe",
      stderr: "pipe",
    });
    cleanups.push(() => {
      try { recordsProc.kill(); } catch {}
    });
    await waitHealthy(recordsPort, recordsProc);

    // Local HTTP external feed (port > 8600 so horizon ssrf.ts allows 127.0.0.1)
    let feedVersion = 1;
    const feedPort = freePort(18800);
    const feedServer = Bun.serve({
      port: feedPort,
      fetch: () => Response.json({ version: feedVersion, items: [feedVersion * 100 + 1, feedVersion * 100 + 2] }),
    });
    cleanups.push(() => feedServer.stop(true));
    const feedTarget = `http://127.0.0.1:${feedPort}`;

    // Configure horizon-vessel env before dynamic import
    process.env.DISCOVERY_ENDPOINT = discoveryUrl;
    process.env.DISCOVERY_URL = discoveryUrl;
    process.env.METABOB_API_KEY = NODE_KEY;
    process.env.VESSEL_ID = "horizon-vessel";
    process.env.VESSEL_ENDPOINT = `http://127.0.0.1:${freePort(18850)}`;
    process.env.HORIZON_AMBIENT_PORTS = "";

    const { bindShape, boundShapes, replayBoundShapes } = await import(join(SUPER, "repos/horizon-vessel/src/bind.ts"));
    const { runWatch } = await import(join(SUPER, "repos/horizon-vessel/src/watch.ts"));
    const { shownRow } = await import(join(SUPER, "repos/human-surface-vessel/ui/src/lib/shown.ts"));

    const recordsCall = async (pointer: Record<string, unknown>, apiKey = NODE_KEY) => {
      const r = await fetch(`http://127.0.0.1:${recordsPort}/v2/impulses/resolve`, {
        method: "POST",
        headers: { "Content-Type": "application/json", Authorization: `ApiKey ${apiKey}` },
        body: JSON.stringify({ impulse: { pointer } }),
      });
      return { ok: r.ok, status: r.status, body: (await r.json().catch(() => null)) as any };
    };

    // Seed credits rule + arm row + shape_schema declaring world_changed as an ask shape
    await recordsCall({ type: "record_write", writer: "owner", role: "owner", row: { shape: "credits", target: "selection", w_person: 1, w_lapse: 1, w_close: 1, gamma: 0.9, depth: 8, input_refs: [] } });
    await recordsCall({ type: "record_write", writer: "owner", role: "owner", row: { shape: "arm", vessel_id: "walk-vessel", arm: "treated", as_of_seq: 0, input_refs: [] } });
    await recordsCall({ type: "record_write", writer: "owner", role: "owner", row: { shape: "shape_schema", target: "request", inputs: [{ shape: "world_changed", ask: true }], input_refs: [] } });

    // 1. Human submits standing intent
    const askWrite = await recordsCall({
      type: "record_write",
      row: { shape: "world_changed", what: "Keep me updated on the live test feed", input_refs: [] },
    }, PERSON_KEY);
    expect(askWrite.ok).toBe(true);
    const humanAskId = String(askWrite.body.id);

    // 2. Bind feed shape with causal lineage back to human ask
    const bindRes = await bindShape({
      shape_name: "live_test_feed",
      answer_shape: "liveTestFeedResult",
      target: feedTarget,
      driver_spec: { kind: "http", method: "GET", path: "/", response_format: "json", mutates: false },
      input_refs: [humanAskId],
      selection_ref: "sel-bind-1",
    });
    expect(bindRes.status).toBe(200);

    // Clear in-memory map and replay from real WAL to verify restart-safe lineage
    boundShapes.clear();
    const replayed = await replayBoundShapes();
    expect(replayed).toBeGreaterThanOrEqual(1);

    // Baseline watch (version 1)
    await runWatch({ write: true });

    // 3. Feed changes to version 2 -> detector emits world_changed with causal input_refs
    feedVersion = 2;
    const w2 = await runWatch({ write: true });
    expect(w2.body.novelty).toBe(1);

    const wcRows = (await recordsCall({ type: "record_read", shape: "world_changed", where: { role: "detector", writer: "horizon-vessel" } })).body as Array<Record<string, unknown>>;
    const ask1 = wcRows.at(-1)!;
    expect(ask1).toBeDefined();
    expect(Array.isArray(ask1.input_refs) && (ask1.input_refs as string[]).length > 0).toBe(true);

    // Verify real records-vessel episode view injects the originating human ask via ancestry!
    const epRead = (await recordsCall({ type: "record_read", episode: "walk-vessel", roots: "all", arm: "beside", after_seq: 0 })).body as { roots?: Array<{ root: Record<string, unknown>; rows: Array<Record<string, unknown>> }> };
    const ask1Ep = epRead.roots?.find((e) => e.root.id === ask1.id);
    expect(ask1Ep?.rows.some((r) => r.id === humanAskId)).toBe(true);

    // 4. Simulate walk calling feed & answering ask1
    const sel1 = (await recordsCall({
      type: "record_write", writer: "walk-vessel", role: "walk",
      row: { shape: "selection", arm: "treated", root: ask1.id, a: "call/live_test_feed", cell: "call/live_test_feed|world_changed", input_refs: [ask1.id] },
    })).body;
    await recordsCall({
      type: "record_write", writer: "walk-vessel", role: "walk",
      row: { shape: "hop", phase: "ended", kind: "call", root: ask1.id, selection_ref: sel1.id, input_refs: [ask1.id, sel1.id] },
    });
    const ans1 = (await recordsCall({
      type: "record_write", writer: "described-shape-vessel", role: "described",
      row: { shape: "answer", root: ask1.id, selection_ref: sel1.id, text: "Feed updated to version 2 (items 201, 202)", input_refs: [ask1.id, sel1.id] },
    })).body;

    // 5. Human surface emits exposure row via real shownRow() and writes it under person key
    const fakeWin = {
      innerWidth: 1280,
      innerHeight: 800,
      document: { querySelectorAll: () => [] },
    } as unknown as Window;
    const expPayload = shownRow([{ id: String(ans1.id), shape: "answer" }], fakeWin, new Date(), "surface") as Record<string, unknown>;
    expect(expPayload.input_refs).toEqual([ans1.id]);
    const expWrite = await recordsCall({ type: "record_write", row: expPayload }, PERSON_KEY);
    expect(expWrite.ok).toBe(true);

    // 6. Watch sees person exposure -> awards r=1 outcome citing ans1.id -> posterior alpha > 1
    const w3 = await runWatch({ write: true });
    expect(w3.body.verified_novelty).toBe(1);

    const outcomes1 = (await recordsCall({ type: "record_read", shape: "outcome" })).body as Array<Record<string, unknown>>;
    const r1Out = outcomes1.find((o) => o.root === ask1.id && o.r === 1);
    expect(r1Out).toBeDefined();
    expect(r1Out?.input_refs).toContain(ans1.id);

    const post1 = (await recordsCall({ type: "posterior", cells: ["call/live_test_feed|world_changed"] })).body as { posts: Array<{ alpha: number; beta: number }> };
    expect(post1.posts[0]!.alpha).toBeGreaterThan(1);

    // 7. Feed changes to version 3 -> ask2 emitted, answered (ans2), NOT consumed by human
    feedVersion = 3;
    const w4 = await runWatch({ write: true });
    expect(w4.body.novelty).toBe(1);
    const wcRows2 = (await recordsCall({ type: "record_read", shape: "world_changed", where: { role: "detector", writer: "horizon-vessel" } })).body as Array<Record<string, unknown>>;
    const ask2 = wcRows2.at(-1)!;
    expect(ask2.id).not.toBe(ask1.id);

    const sel2 = (await recordsCall({
      type: "record_write", writer: "walk-vessel", role: "walk",
      row: { shape: "selection", arm: "treated", root: ask2.id, a: "call/live_test_feed", cell: "call/live_test_feed|world_changed", input_refs: [ask2.id] },
    })).body;
    await recordsCall({
      type: "record_write", writer: "walk-vessel", role: "walk",
      row: { shape: "hop", phase: "ended", kind: "call", root: ask2.id, selection_ref: sel2.id, input_refs: [ask2.id, sel2.id] },
    });
    const ans2 = (await recordsCall({
      type: "record_write", writer: "described-shape-vessel", role: "described",
      row: { shape: "answer", root: ask2.id, selection_ref: sel2.id, text: "Feed updated to version 3", input_refs: [ask2.id, sel2.id] },
    })).body;

    // 8. Feed changes to version 4 while ask2 is answered-but-unconsumed -> MUST NOT lock!
    feedVersion = 4;
    const w5 = await runWatch({ write: true });
    expect(w5.body.novelty).toBe(1);

    // Verify ask2 was superseded cleanly AND its outcome cites ans2.id
    const outcomes2 = (await recordsCall({ type: "record_read", shape: "outcome" })).body as Array<Record<string, unknown>>;
    const supOut = outcomes2.find((o) => o.root === ask2.id && o.r === 0 && o.why === "superseded_novelty_ask");
    expect(supOut).toBeDefined();
    expect(supOut?.input_refs).toContain(ans2.id);
  });

  test("[MUST-FAIL] Sequence 2: Compound — numeric-ID traceCompile -> activity_template admission -> run/<tpl> executes with 0 Floor calls", async () => {
    const seq2Disc = Bun.serve({
      port: 0,
      fetch: async (req) => {
        const url = new URL(req.url);
        if (url.pathname === "/resolve") {
          const { pointer } = (await req.json()) as { pointer?: Record<string, unknown> };
          if (pointer?.type === "vesselCapability") {
            return Response.json({ content: { vessels: [{ vesselId: "horizon-vessel" }] } });
          }
          if (pointer?.type === "shapeDescriptions") {
            return Response.json({ content: { shape_inputs: { hn_topstories: { type: "object", properties: {} }, hn_item: { type: "object", properties: { id: { type: "number" } }, required: ["id"] } }, shape_answers: { hn_topstories: "hnTopstoriesResult", hn_item: "hnItemResult" } } });
          }
          return Response.json({ content: [] });
        }
        return Response.json({ ok: true });
      },
    });
    cleanups.push(() => seq2Disc.stop(true));

    const recDataDir = join(TMP, "records-seq2-import");
    mkdirSync(recDataDir, { recursive: true });
    process.env.RECORDS_VESSEL_ID ??= "records-vessel";
    process.env.RECORDS_PORT ??= String(freePort(18750));
    process.env.RECORDS_ENDPOINT ??= `http://127.0.0.1:${process.env.RECORDS_PORT}`;
    process.env.RECORDS_DATA_DIR ??= recDataDir;
    process.env.IDENTITY_VESSEL_URL ??= `http://127.0.0.1:${seq2Disc.port}`;
    process.env.WALK_VESSEL_ID = "walk-vessel";
    process.env.WALK_PORT = "8530";
    process.env.WALK_ENDPOINT = "http://127.0.0.1:8530";
    process.env.DISCOVERY_URL = `http://127.0.0.1:${seq2Disc.port}`;
    process.env.METABOB_API_KEY = "mb-test-seq2";

    const { traceCompile } = await import(join(SUPER, "repos/local-tools-vessel/src/trace-compile.ts"));
    const { isCleanEarnedTemplate } = await import(join(SUPER, "repos/records-vessel/src/store.ts"));
    const { applicable } = await import(join(SUPER, "repos/walk-vessel/src/applicable.ts"));
    const { bind } = await import(join(SUPER, "repos/walk-vessel/src/bind.ts"));

    const ts = (n: number) => new Date(1700000000000 + n * 1000).toISOString();
    const mkEp = (idx: number, baseSeq: number, storyId: number) => {
      const rootId = `ep-root-${idx}`;
      const s0 = `sel-${idx}-0`, c0 = `call-${idx}-0`, h0s = `hs-${idx}-0`, h0e = `he-${idx}-0`, r0 = `res-${idx}-0`;
      const s1 = `sel-${idx}-1`, c1 = `call-${idx}-1`, h1s = `hs-${idx}-1`, h1e = `he-${idx}-1`, r1 = `res-${idx}-1`;
      const outId = `out-${idx}`;
      return [
        { id: rootId, seq: baseSeq + 0, t: ts(baseSeq + 0), shape: "world_changed", role: "detector", writer: "horizon-vessel", what: `HN changed #${idx}`, input_refs: [] },
        { id: s0, seq: baseSeq + 1, t: ts(baseSeq + 1), shape: "selection", role: "walk", writer: "walk-vessel", root: rootId, a: "call/hn_topstories", input_refs: [rootId] },
        { id: h0s, seq: baseSeq + 2, t: ts(baseSeq + 2), shape: "hop", role: "walk", writer: "walk-vessel", phase: "started", kind: "call", root: rootId, selection_ref: s0, call_id: c0, pointer_type: "hn_topstories", args: {}, input_refs: [rootId, s0] },
        { id: r0, seq: baseSeq + 3, t: ts(baseSeq + 3), shape: "hnTopstoriesResult", role: "walk", writer: "horizon-vessel", root: rootId, selection_ref: s0, call_id: c0, data: [storyId, storyId + 1], input_refs: [rootId, s0] },
        { id: h0e, seq: baseSeq + 4, t: ts(baseSeq + 4), shape: "hop", role: "walk", writer: "walk-vessel", phase: "ended", kind: "call", root: rootId, selection_ref: s0, call_id: c0, pointer_type: "hn_topstories", output_shape: "hnTopstoriesResult", output: { shape: "hnTopstoriesResult", data: [storyId, storyId + 1] }, input_refs: [rootId, s0, r0] },
        { id: s1, seq: baseSeq + 5, t: ts(baseSeq + 5), shape: "selection", role: "walk", writer: "walk-vessel", root: rootId, a: "call/hn_item", input_refs: [rootId, r0] },
        { id: h1s, seq: baseSeq + 6, t: ts(baseSeq + 6), shape: "hop", role: "walk", writer: "walk-vessel", phase: "started", kind: "call", root: rootId, selection_ref: s1, call_id: c1, pointer_type: "hn_item", args: { id: storyId }, input_refs: [rootId, s1, r0] },
        { id: r1, seq: baseSeq + 7, t: ts(baseSeq + 7), shape: "hnItemResult", role: "walk", writer: "horizon-vessel", root: rootId, selection_ref: s1, call_id: c1, title: `Story ${storyId}`, input_refs: [rootId, s1, r0] },
        { id: h1e, seq: baseSeq + 8, t: ts(baseSeq + 8), shape: "hop", role: "walk", writer: "walk-vessel", phase: "ended", kind: "call", root: rootId, selection_ref: s1, call_id: c1, pointer_type: "hn_item", output_shape: "hnItemResult", output: { shape: "hnItemResult", title: `Story ${storyId}` }, input_refs: [rootId, s1, r1] },
        { id: outId, seq: baseSeq + 9, t: ts(baseSeq + 9), shape: "outcome", role: "person", writer: "u1", root: rootId, r: 1, input_refs: [rootId, r1] },
      ];
    };

    const rows = [...mkEp(1, 10, 50883914), ...mkEp(2, 30, 60994021)];
    const writtenTemplates: Array<Record<string, unknown>> = [];
    const compiled = await traceCompile({ rows, write: true, selection_ref: "sel-tc-1" }, {
      write: async (row) => {
        writtenTemplates.push(row);
        return true;
      },
    });

    expect(compiled.written).toBeGreaterThanOrEqual(1);
    const tpl = writtenTemplates.find((r) => r.shape === "activity_template") as {
      sig: { in: string[]; out: string[] };
      calls: Array<{ shape: string; pointer?: Record<string, unknown> }>;
      offer_at?: number;
    } | undefined;
    expect(tpl).toBeDefined();
    expect(tpl!.calls.length).toBe(2);
    expect(tpl!.calls[0]!.shape).toBe("hn_topstories");
    expect(tpl!.calls[1]!.shape).toBe("hn_item");
    expect(tpl!.calls[1]!.pointer?.id).toBe("{{ calls.0.output.data.0 }}");

    // Episode #3: records-vessel admits compiled template & walk-vessel applicable() offers run/<tpl> without Floor LLM
    const tplRow = { id: "tpl-hn-1", seq: 60, t: ts(60), role: "walk", writer: "trace-compiler", ...tpl } as any;
    expect(isCleanEarnedTemplate(tplRow)).toBe(true);

    const ep3Root = { id: "ep-root-3", seq: 70, t: ts(70), shape: "world_changed", role: "detector", writer: "horizon-vessel", what: "HN changed #3", input_refs: [] } as any;
    const cands = await applicable([tplRow, ep3Root], [], Date.now(), { root: "ep-root-3", shared: new Set(["tpl-hn-1"]) });
    const runOpt = cands.find((c) => c.id === "run/tpl-hn-1" && c.kind === "run");
    expect(runOpt).toBeDefined();

    // Binding resolves numeric ID back to exact JS number
    const bound = bind(tpl!.calls[1]!.pointer ?? {}, {
      sig: { in: [ep3Root] },
      calls: [{ output: { shape: "hnTopstoriesResult", data: [70112233, 70112234] }, call_id: "c0" }],
    });
    expect(bound.unbound).toEqual([]);
    const resolvedArgs = bound.value as Record<string, unknown>;
    expect(resolvedArgs.id).toBe(70112233);
    expect(typeof resolvedArgs.id).toBe("number");
  });

  test("[MUST-FAIL] Sequence 3: Evolve on r=0 — gradient retention, rotating-read anti-stall, and provider_utility gap lifecycle", async () => {
    // 3a. Gradient retention in real described-shape-vessel across 22 x 8 KiB reads
    const descPort = freePort(18900);
    const KEY = "key-seq3";
    let capturedPrompt = "";
    const bigText = "X".repeat(8192);
    const schemaRow = {
      id: "schema-req", seq: 2, t: "2026-12-13T00:00:02Z", shape: "shape_schema", role: "owner", writer: "owner",
      target: "request", description: "Choose next call",
      context_budget: 16000, keep_share: 0.5, rank_context: true,
      inputs: ["world_changed"],
      context: [
        { answers_a_call: true, keep: true },
        { shape: "outcome", keep: true },
        "request",
      ],
      schema: { type: "object", anyOf: [{ required: ["pointer"] }, { required: ["none"] }], properties: { none: { type: "string" }, pointer: { type: "object" } } },
      input_refs: [],
    };
    const channelRow = {
      shape: "channel", id: "ch1",
      calls: [{ pointer: { type: "llm_completion", model: "m1" }, input_field: "prompt", output_field: "content", producer_field: "model" }],
    };
    const fakeRows: Array<Record<string, unknown>> = [
      { id: "root-3a", seq: 1, t: "2026-12-13T00:00:01Z", shape: "world_changed", role: "person", writer: "u1", what: "Show top HN stories", input_refs: [] },
      { id: "out-r0", seq: 3, t: "2026-12-13T00:00:03Z", shape: "outcome", role: "person", writer: "u1", root: "root-3a", r: 0, why: "wrong_format", note: "GRADIENT_SENTINEL: stop returning raw IDs", input_refs: ["root-3a"] },
      ...Array.from({ length: 24 }, (_, i) => ({
        id: `read-${i}`, seq: 10 + i, t: `2026-12-13T00:00:${String(10 + i).padStart(2, "0")}Z`,
        shape: "codeReadResult", role: "walk", writer: "local-tools-vessel", root: "root-3a",
        call_id: `call-${i}`, path: `src/file-${i}.ts`, content: "X".repeat(i < 16 ? 700 : 120), input_refs: ["root-3a"],
      })),
      ...Array.from({ length: 30 }, (_, i) => ({
        id: `req-${i}`, seq: 40 + i, t: `2026-12-13T00:01:${String(i).padStart(2, "0")}Z`,
        shape: "request", role: "described", writer: "described-shape-vessel", root: "root-3a",
        pointer: { type: "code_read", path: `src/file-${i}.ts`, note: "Y".repeat(120) }, input_refs: ["root-3a"],
      })),
      { id: "sel-prod-1", seq: 80, t: "2026-12-13T00:02:00Z", shape: "selection", role: "walk", writer: "walk-vessel", root: "root-3a", a: "produce/request/ch1", input_refs: ["root-3a"] },
    ];

    const fakeBus = Bun.serve({
      port: 0,
      fetch: async (req) => {
        const url = new URL(req.url);
        if (url.pathname === "/register") return Response.json({ ok: true });
        if (url.pathname === "/heartbeat") return Response.json({ nextHeartbeatMs: 600000 });
        if (url.pathname === "/v1/auth/resolve") return Response.json({ success: false }, { status: 401 });
        if (url.pathname === "/resolve") {
          const { pointer } = (await req.json()) as { pointer: Record<string, unknown> };
          if (pointer.type === "record_read" && pointer.shape === "shape_schema") {
            return Response.json([schemaRow]);
          }
          if (pointer.type === "record_read" && (pointer.shape === "shape_description" || pointer.shape === "requires")) {
            return Response.json([]);
          }
          if (pointer.type === "record_read" && pointer.shape === "channel") {
            return Response.json([channelRow]);
          }
          if (pointer.type === "record_read") {
            const ids = Array.isArray(pointer.ids) ? (pointer.ids as string[]) : undefined;
            const out = ids ? fakeRows.filter((r) => ids.includes(String(r.id))) : fakeRows;
            return Response.json(out);
          }
          if (pointer.type === "shapeDescriptions") {
            return Response.json({ content: { shape_descriptions: {} } });
          }
          if (pointer.type === "posterior") {
            const cells = Array.isArray(pointer.cells) ? (pointer.cells as string[]) : [];
            // Give outcome a low posterior (< 0.5) just like live WAL where r=1 closes episodes
            return Response.json({
              at_seq: 40,
              posts: cells.map((c) => c.endsWith("|outcome") ? { alpha: 1, beta: 20 } : { alpha: 10, beta: 2 }),
            });
          }
          if (pointer.type === "llm_completion") {
            capturedPrompt = String(pointer.prompt ?? "");
            return Response.json({ content: JSON.stringify({ none: "done" }), model: "m1" });
          }
          if (pointer.type === "record_write") {
            return Response.json({ id: "written-1", ...(pointer.row as object) });
          }
          return Response.json({ error: "not found" }, { status: 404 });
        }
        return new Response("not found", { status: 404 });
      },
    });
    cleanups.push(() => fakeBus.stop(true));

    const descProc = Bun.spawn([process.execPath, "src/index.ts"], {
      cwd: join(SUPER, "repos/described-shape-vessel"),
      env: {
        PATH: process.env.PATH ?? "",
        HOME: process.env.HOME ?? "",
        NO_PROXY: "127.0.0.1,localhost",
        no_proxy: "127.0.0.1,localhost",
        DESCRIBED_VESSEL_ID: "described-shape-vessel",
        DESCRIBED_PORT: String(descPort),
        DESCRIBED_ENDPOINT: `http://127.0.0.1:${descPort}`,
        DISCOVERY_URL: `http://127.0.0.1:${fakeBus.port}`,
        IDENTITY_VESSEL_URL: `http://127.0.0.1:${fakeBus.port}`,
        METABOB_API_KEY: KEY,
      },
      stdout: "pipe",
      stderr: "pipe",
    });
    cleanups.push(() => {
      try { descProc.kill(); } catch {}
    });
    await waitHealthy(descPort, descProc);

    const allRefs = fakeRows.map((r) => String(r.id));
    const prodRes = await fetch(`http://127.0.0.1:${descPort}/v2/impulses/resolve`, {
      method: "POST",
      headers: { "Content-Type": "application/json", Authorization: `ApiKey ${KEY}` },
      body: JSON.stringify({
        impulse: {
          pointer: {
            type: "request",
            shape: "request",
            via_ref: "ch1",
            input_refs: allRefs,
            selection_ref: "sel-prod-1",
            call_id: "c-req",
          },
        },
      }),
    });
    expect(prodRes.ok).toBe(true);
    expect(capturedPrompt).toContain("GRADIENT_SENTINEL: stop returning raw IDs");

    // 3b. Anti-stall across rotating read-only exploratory tools in walk-vessel
    process.env.WALK_VESSEL_ID ??= "walk-vessel";
    process.env.WALK_PORT ??= "8530";
    process.env.WALK_ENDPOINT ??= "http://127.0.0.1:8530";
    process.env.DISCOVERY_URL ??= `http://127.0.0.1:${fakeBus.port}`;
    process.env.METABOB_API_KEY ??= KEY;
    const { stalls } = await import(join(SUPER, "repos/walk-vessel/src/loop.ts"));

    const shared = [
      { id: "sr", seq: 1, shape: "stall_rule", role: "owner", after_rows: 1000, ends_after: 2 },
      { id: "rh", seq: 2, shape: "rhythm", role: "owner", target: "stall", every_ms: 900_000, max_hops_without_progress: 4 },
    ] as any;
    const root3b = { id: "r3b", seq: 10, shape: "world_changed", role: "person", what: "find bug" } as any;
    const readTools = [
      { tool: "code_read", outShape: "codeReadResult" },
      { tool: "code_grep", outShape: "codeGrepResult" },
      { tool: "code_files", outShape: "codeFilesResult" },
      { tool: "record_read", outShape: "recordReadResult" },
      { tool: "git_status", outShape: "gitStatus" },
    ];
    const ep3bRows: any[] = [root3b];
    let sSeq = 11;
    for (let i = 0; i < readTools.length; i++) {
      const { tool, outShape } = readTools[i]!;
      ep3bRows.push(
        { id: `sel3b-${i}`, seq: sSeq++, shape: "selection", role: "walk", root: "r3b", a: `call/${tool}`, input_refs: ["r3b"] },
        { id: `hs3b-${i}`, seq: sSeq++, shape: "hop", phase: "started", kind: "call", role: "walk", root: "r3b", selection_ref: `sel3b-${i}`, call_id: `c3b-${i}`, pointer_type: tool, input_refs: ["r3b"] },
        { id: `out3b-${i}`, seq: sSeq++, shape: outShape, role: "walk", root: "r3b", selection_ref: `sel3b-${i}`, call_id: `c3b-${i}`, input_refs: ["r3b"] },
        { id: `he3b-${i}`, seq: sSeq++, shape: "hop", phase: "ended", kind: "call", role: "walk", root: "r3b", selection_ref: `sel3b-${i}`, call_id: `c3b-${i}`, pointer_type: tool, output_shape: outShape, input_refs: ["r3b"] },
      );
    }
    const stallOut = stalls(shared, [{ root: root3b, rows: ep3bRows }], [{ root: "r3b" }], sSeq + 5, Date.now());
    expect(stallOut.some((r) => r.kind === "stall" && r.reason === "no_progress")).toBe(true);

    // 3c. Sole/best shape provider r=0 collapse opens walkable provider_utility gap & closes via gapObservation on r=1 recovery
    const { posteriorDriftCheck } = await import(join(SUPER, "repos/local-tools-vessel/src/posterior-drift.ts"));
    const ts = (n: number) => new Date(1700000000000 + n * 1000).toISOString();
    const mkProviderEp = (idx: number, baseSeq: number, rVal: 0 | 1) => [
      { id: `pe-${idx}`, seq: baseSeq + 0, t: ts(baseSeq + 0), shape: "world_changed", role: "person", writer: "u1", what: `ask ${idx}`, input_refs: [] },
      { id: `ps-${idx}`, seq: baseSeq + 1, t: ts(baseSeq + 1), shape: "selection", role: "walk", writer: "walk-vessel", root: `pe-${idx}`, a: "call/feed_broken", input_refs: [`pe-${idx}`] },
      { id: `ph-${idx}`, seq: baseSeq + 2, t: ts(baseSeq + 2), shape: "hop", phase: "ended", kind: "call", role: "walk", writer: "walk-vessel", root: `pe-${idx}`, selection_ref: `ps-${idx}`, pointer_type: "feed_broken", input_refs: [`pe-${idx}`, `ps-${idx}`] },
      { id: `pr-${idx}`, seq: baseSeq + 3, t: ts(baseSeq + 3), shape: "feedBrokenResult", role: "walk", writer: "horizon-vessel", root: `pe-${idx}`, selection_ref: `ps-${idx}`, ok: true, input_refs: [`pe-${idx}`, `ps-${idx}`] },
      { id: `po-${idx}`, seq: baseSeq + 4, t: ts(baseSeq + 4), shape: "outcome", role: "person", writer: "u1", root: `pe-${idx}`, r: rVal, input_refs: [`pe-${idx}`, `pr-${idx}`] },
    ];

    const collapseRows = [
      { id: "repo-hz", seq: 1, t: ts(1), shape: "repository", role: "owner", writer: "owner", repo: "horizon-vessel", vessel_id: "horizon-vessel", branch: "dev", input_refs: [] },
      ...mkProviderEp(1, 10, 0),
      ...mkProviderEp(2, 20, 0),
      ...mkProviderEp(3, 30, 0),
    ];

    const written1: Array<Record<string, unknown>> = [];
    await posteriorDriftCheck({ rows: collapseRows, write: true }, {
      write: async (row) => { written1.push(row); return true; },
    });

    const openedGap = written1.find((r) => r.shape === "gap" && r.status === "open" && r.category === "provider_utility");
    expect(openedGap).toBeDefined();
    expect(openedGap?.gap_id).toBe("provider-utility:horizon-vessel:feed_broken");
    expect(openedGap?.walkable).toBe(true);
    expect(openedGap?.target_repo).toBe("horizon-vessel");
    expect(openedGap?.vessel_id).toBe("horizon-vessel");
    // Must NOT set `repo` so records-vessel fold.ts:406 admits detector operational_verified:true credit
    expect(openedGap?.repo).toBeUndefined();

    // Now simulate walk fixing horizon-vessel and 2 subsequent episodes settling r=1
    const gapRow = { id: "gap-pu-1", seq: 50, t: ts(50), role: "detector", writer: "posterior-drift-detector", ...openedGap };
    const recoveryRows = [
      ...collapseRows,
      gapRow,
      { id: "sel-fix-1", seq: 55, t: ts(55), shape: "selection", role: "walk", writer: "walk-vessel", root: "gap-pu-1", a: "call/git_land", input_refs: ["gap-pu-1"] },
      { id: "iw-1", seq: 60, t: ts(60), shape: "infra_window", role: "owner", writer: "pull-sync", repos: ["horizon-vessel"], input_refs: [] },
      ...mkProviderEp(4, 70, 1),
      ...mkProviderEp(5, 80, 1),
    ];

    const written2: Array<Record<string, unknown>> = [];
    await posteriorDriftCheck({ rows: recoveryRows, write: true }, {
      write: async (row) => { written2.push(row); return true; },
    });

    const obs = written2.find((r) => r.shape === "gapObservation" && r.gap_id === "provider-utility:horizon-vessel:feed_broken");
    expect(obs).toBeDefined();
    expect(obs?.operational_verified).toBe(true);
    expect(obs?.after).toBe("passed");
    expect(obs?.verified_selection_ref).toBe("sel-fix-1");

    const closedGap = written2.find((r) => r.shape === "gap" && r.gap_id === "provider-utility:horizon-vessel:feed_broken" && r.status === "closed");
    expect(closedGap).toBeDefined();
  });
});
