#!/usr/bin/env bun
const OBS_DIR = "/workspace/observations";
const stamp = new Date().toISOString().replace(/[:.]/g, "-");
const outPath = `${OBS_DIR}/orthogonal-${stamp}.json`;
const result: Record<string, unknown> = {
  at: new Date().toISOString(), action: "observe_orthogonal_refresh", out_path: outPath, };
try {
  const proc = Bun.spawn(["/root/.bun/bin/bun", "/vessels/development-vessel/src/cli.ts", "run-activity", "development-vessel:observe-orthogonal-patterns", "--var",
      `out_path=${outPath}`,
    ], {
      env: { ...process.env, WORKSPACE_ROOT: "/workspace" }, stdout: "pipe", stderr: "pipe", }, );
  await proc.exited;
  result["exit_code"] = proc.exitCode;
  const raw = await Bun.file(outPath).text().catch(() => "");
  const cleaned = raw.replace(/^﻿/, "")
    .replace(/^```(?:json)?\s*\n?/i, "")
    .replace(/\n?```\s*$/i, "")
    .trim();
  let decisions: unknown[] = [];
  try { const parsed = JSON.parse(cleaned);
    decisions = Array.isArray(parsed) ? parsed : [];
  } catch { }
  result["decision_count"] = decisions.length;
  if (decisions.length > 0) {
    await Bun.write(outPath, JSON.stringify(decisions, null, 2));
    const latest = `${OBS_DIR}/orthogonal-latest.json`;
    const { unlink, symlink } = await import("node:fs/promises");
    await unlink(latest).catch(() => {});
    await symlink(outPath, latest);
    result["latest_updated"] = true;
    result["kinds"] = decisions.map((d) => (d as { kind?: string }).kind).filter(Boolean);
  } else {
    result["latest_updated"] = false;
    result["reason"] = "no decisions produced — not repointing latest (kept prior observations)"; }
} catch (err) { result["error"] = err instanceof Error ? err.message.slice(0, 200) : String(err); }
console.log(JSON.stringify(result));
