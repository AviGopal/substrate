// walk-owner-seed-write-in-clone.test.ts — Phase 3 A5: CHANGE_TOOLS requires rows were removed from walk-owner-seed.ts.
import { afterAll, beforeAll, describe, expect, test } from "bun:test"
import { mkdtempSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"

type Row = Record<string, any>
const ROOT = resolve(import.meta.dir, "../..")
const SEED = join(ROOT, "scripts/substrate/walk-owner-seed.ts")
const T = mkdtempSync(join(tmpdir(), "wos-writeclone-"))
let seeded: Row[] = []

beforeAll(async () => {
  const rows: Row[] = []
  const server = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: async (req) => {
    const p = (((await req.json().catch(() => ({}))) as Row).pointer ?? {}) as Row
    if (p.type === "record_read") return Response.json(rows.filter((r) => r.shape === p.shape))
    if (p.type === "record_write") { const r = { ...p.row, id: `o${rows.length + 1}`, seq: rows.length + 1, role: p.role }; rows.push(r); return Response.json(r) }
    return Response.json({ error: "Not found" }, { status: 404 })
  } })
  await Bun.write(join(T, "walk-owner-seed.ts"), Bun.file(SEED))
  const p = Bun.spawn([process.execPath, join(T, "walk-owner-seed.ts")], { env: { PATH: process.env.PATH ?? "", DISCOVERY_URL: `http://127.0.0.1:${server.port}`, METABOB_API_KEY: `mb-wc-${"k".repeat(32)}` }, stdout: "pipe", stderr: "pipe" })
  await p.exited; server.stop(true); seeded = rows
})
afterAll(() => rmSync(T, { recursive: true, force: true }))

describe("the seed's rows", () => {
  test("[A5] per-writer gitWorktree requires rows are removed; only git_worktree requires rows remain", () => {
    const req = seeded.filter((r) => r.shape === "requires")
    expect(req.every((r) => r.for === "git_worktree")).toBe(true)
    expect(req.map((r) => r.needs).sort()).toEqual(["change_wanted", "gap"])
  })
})
