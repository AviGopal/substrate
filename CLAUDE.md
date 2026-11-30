# CLAUDE.md

Guidance for Claude Code when working in this repository. This document is
**timeless and behavioral**: it describes the decisions that govern the system and
the flows through which you interact with it. It does not carry status, versions,
dates, or instance names — current state lives in the running substrate and is
queried, not memorized. When this document and the running system disagree, the
running system is authoritative; file the discrepancy as a gap.

Canonical ontology (read before implementing anything):
[`docs/architecture/IMPULSE_ACTIVITY_FOUNDATION.md`](docs/architecture/IMPULSE_ACTIVITY_FOUNDATION.md).
Execution model: [`docs/architecture/SUBSTRATE_AS_SOFTWARE.md`](docs/architecture/SUBSTRATE_AS_SOFTWARE.md).
Learning dynamics: [`docs/architecture/SUBSTRATE_AS_DYNAMICS.md`](docs/architecture/SUBSTRATE_AS_DYNAMICS.md).

---

## What this system is

A **substrate** is one full deployment of a vessel fleet that develops itself.
Its ontology rests on **four primitives** (**Impulse**, **Pointer/Shape**, **Resolver**, **Vessel**) and five architectural mechanisms (**A1–A5**):

- **Impulse**: an immutable event carrying a lazy **Pointer/Shape** payload.
- **Pointer/Shape**: a lazy reference plus a **shape** name (a routing-and-reasoning key). Shapes flow across vessels so raw payloads stay where their data lives rather than passing through prompts.
- **Resolver**: a deterministic, pattern, or LLM capability that consumes and produces shapes. The LLM is one resolver among many — never a hardcoded black-box controller.
- **Vessel**: bundles resolvers where their data lives and advertises their shapes through a discovery registry — the only fixed point; all routing is dynamic.
- **A1–A5 Execution & Learning Loop**:
  - **A1 (Dynamic Shape Walk)**: `walk-vessel` walks backward/forward over advertised shapes via discovery, binding data shape-to-shape and judging reach honestly.
  - **A2 (Shaped Posteriors & Credits)**: every execution is traced; Thompson posteriors and owner `credits` (with surprise/durability gating) grade selection over real outcomes.
  - **A3 (Deterministic Trace Compilation)**: `trace_compile` extracts repeated reached traces into reusable `activity_template` rows (offered once earned), and `posterior_drift_check` detects drift — templates are compiled from evidence, never hand-guessed by an LLM.
  - **A4 (Ephemeral Floor)**: when no learned template matches, the walk emits an ephemeral 1–6 step `request` plan (`calls` of `{ shape, pointer }` chosen from advertised `shapeDescriptions` / `shape_inputs`), matching a conventional agent while tracing every step.
  - **A5 (Minimal Owner Seed)**: `walk-owner-seed.ts` seeds only minimal structural rows (`prior`, `channel`, `arm`, `failure_rule`, `stall_rule`, `credits`, core `shape_schema` definitions, and standing maintenance rhythms) — without hand-coded tool `requires` chains or bespoke workflow DSL rules.

**What it is for, in one line.** The system factorizes the environment into
observable shapes, learns to produce the shapes necessary for reach, and chooses
what to do next based on the shapes. **Continuity** is the shape outputs of one
step being consumed by the next, with reached traces compiled into reusable
`activity_template` pathways wherever another goal passes through the same
shapes. Every choice is a measured state transition, and a break anywhere in
that chain is recovered by the system itself within seconds.

The system develops itself: it authors its own code changes, verifies them, lands
its own commits, detects its own gaps, and fills idle capacity with condition-driven
work. Your role is defined relative to that (see "The operator role").

## The execution expectation

This is the contract every piece of work is measured against.

**Floor — Ephemeral Floor (A4), parity with a conventional agent.** Given any
arbitrary task, the substrate must at worst match what a ReAct-style agent
(reason → act → observe, looped) would do: emit a short ephemeral `request`
plan (1–6 `{ shape, pointer }` calls) over advertised resolvers and iterate on
the observed outputs. No goal should be structurally out of reach just because
no learned pathway exists yet — and every ephemeral step lands in a durable
trace.

**Ceiling — Compiled Pathway (A3).** A task the system has solved before runs
over a compiled `activity_template` whose shape signature covers the goal:
cheaper, faster, and more reliable than re-deriving, because its posterior is
earned from prior reached executions.

**The middle — first/last-mile adaptation.** A task *similar* to a compiled
pathway reuses the existing body and walks only the difference: adapting the
entry (first mile) or exit (last mile) via ephemeral steps rather than rejecting
the pathway or re-deriving from scratch.

**Reach is mechanism correctness, not a metric.** Any arbitrary goal walk should
reach with high probability (~90%) *regardless of priors* — reach failures are
information-availability failures, not capability failures: everything needed is
already in the code, the specs, and the concept graph, and the fix is making the
right information available at the right time. A high reach rate on trivial goals
is a gamed metric; the expectation applies to useful work.

When the observed behavior falls short of this contract, that shortfall is a gap:
file it, coax the substrate to close it, and verify the closure. Do not silently
absorb the work.

## How work happens: dispatch, don't edit

Development flows **through** the substrate so every change produces a trace and
feeds the learning loop. The agent-facing surface is the **metabob-mcp cockpit**
(the IDE analogue of the human's Obsidian surface; not an internal component).
Full workflow guidance: the `metabob-substrate` skill. The tools below are the
metabob cockpit tools, named here by their bare names; the prefix a client shows
in front of them depends on how it registered the MCP server.

| Plane | Tool | Use |
|---|---|---|
| ACT | `run_goal` | Dispatch and wait: `goalDispatchAsync` through discovery, then short `goalWalkState` polls until the goal leaves running or ~290 s pass; past that the reply carries the `dispatchId` for `goal_status`. No request is held open. Short one-shot goals. |
| ACT | `run_goal_async` | Default for anything non-trivial; returns a `dispatchId`. |
| TRACK | `goal_status` | Poll a dispatch; the primary line is the honest `reached` verdict. |
| REASON | `goal_reasoning` | Reconstruct the walk's decision log — *why* it reached or fell short. |
| FEEDBACK | `provide_feedback` | Record an operator verdict into the oracle corpus. Measured feedback, not advice. |
| INSPECT | `registry_query` | The live shape vocabulary and who serves what. |
| INSPECT | `execution_trace` | Durable trace by execution id. |
| INSPECT | `resolve_impulse` | Escape hatch: resolve/write any impulse shape. Prefer dedicated tools. |

**The canonical loop:** `run_goal_async` → `goal_status` (read `reached`) →
`goal_reasoning` (why) → `provide_feedback` (verdict → corpus).

**Flows that follow from this:**

- **Code changes are goals.** A goal naming a `repos/<vessel>/src/…` file runs
  through the `walk-vessel` goal walk, which reads, edits, tests, and lands a
  traced commit via `git_land`. Name the file and describe the change clearly;
  keep one cohesive change per goal.
- **`reached`, not `status`.** `status` is only the template exit status. Hollow
  completion (`completed` + `reached:false`) and satisfier reaches (`failed` +
  `reached:true`) are both common. When stakes are high, read the actual diff or
  output — a change can typecheck and pass the reach gate yet not do what was
  asked. A trace's substantive content, not its status field, is the evidence.
- **Direct edits are gated.** `Write`/`Edit` on `repos/<vessel>/src/**` is blocked
  by a PreToolUse hook (fails open when the substrate is unreachable). A conscious
  one-off bypass sets `SUBSTRATE_ALLOW_DIRECT_EDIT=1`. Edits to `docs/`, `scripts/`,
  `openspec/`, `.claude/`, tests, and config are never gated.
- **Query the system, not the cache.** Current metrics, registry contents, gap
  state, and report shapes come from the running substrate (`registry_query`,
  report-shape resolves), not from memory files or this document.
- **Dispatches are attributable.** Every dispatch carries an `operator:<id>` tag
  into the trace.

## The laws

Standing decisions, each with the reason it exists. Violating one of these is
drift even when the immediate result looks fine.

1. **Everything behavioral is a shape.** Runtime behavior must be steered by
   shaped impulses read at use time. Env vars, config files, and in-process
   constants are bootstrap-only (secrets, ports, identity): they are frozen at
   process start, invisible to traces and the walk, and unlearnable. Never gate
   behavior behind anything the system cannot observe through a shaped impulse.

2. **Behaviors are activities.** Every taught behavior is minted as an activity —
   selectable by Thompson, graded by traces, composable, replaceable by a better
   variant. A behavior that exists only as a resolver (or only as an operator's
   curl habit) is invisible to the learning loop. Resolvers are thin primitives
   that vessels earn slowly with evidence; activities are cheap to mint and cheap
   to retire.

3. **Reuse before mint.** Before creating a new activity or resolver, find an
   existing producer of the needed output shape and compose with it. A duplicate
   mint is a fresh uninformed cell that splits selection traffic and raises the
   growth rate the learning loop must outpace; reuse sharpens an existing
   posterior and adds a composition edge. Minting is the justified exception:
   a true gap with no existing producer, or variant-first repair of a measured
   weak family. **A wrong mint is negative value, not zero** — even when its
   dispatch goes green.

4. **Activities are earned by doing, not declared.** The proper origin of an
   activity is extraction from a reached execution (the ribosome), not an
   operator uploading a hand-written template. Declared-but-never-walked
   templates are hollow.

5. **Pace is a rhythm, not a throttle; boredom is condition-driven selection.**
   Cadence lives in the pool as time-shaped rhythm impulses the selector reads,
   not in static intervals, timers, or concurrency clamps. Boredom means: when
   idle, select what to do from current conditions (open-gap demand, rhythm due
   state, learning-mode signals) folded into selection weights.

6. **Don't rob the substrate's self-maintenance.** When its self-development
   fails, the failure is training signal: file it as a gap and let the system
   learn the repair. Hand-completing its work steals the lesson. Equally,
   **failure mints structure** — every observed bug class gets three questions:
   how do I patch this instance, what activity would detect this class without
   me, and what goal should the system have generated from this observation?
   If the operator authored the goal by hand, the missing generator is itself
   the gap.

7. **Measure by the gap triple.** Progress is (1) gap close rate, (2) gap latency
   from detection to close, (3) solution durability — gaps don't reappear wearing
   different hats. Activity counts, dispatch volume, and token spend are not
   progress. The goal of gap management is **learned disposition**: the system
   learns which gaps to close now, which can wait, which need more information,
   and which aren't worth closing.

8. **Information at the right time.** Confabulation and fixation are downstream
   of information starvation, not model weakness. The fix for a wrong output is
   rarely a bigger prompt — it is making the load-bearing fact (a schema, a
   contract, a prior trace) available as an impulse at the moment of use.

9. **Docs are expectations; write them timelessly.** A document is an expectation
   the system holds about itself — closure means verifying reality against it.
   Operator-facing docs describe behavior a reader can expect, never dated
   status, instance names, or ticket ids (those belong in commit messages,
   traces, and the gap store). Documentation alignment is itself substrate work
   (the docs-align loop), not a manual chore to absorb.

10. **Memory belongs to the system.** The substrate's records and concept stores
    (`records-vessel` WAL and `concept-db`) are authoritative; operator-
    side memory files are a derived cache. Session hooks inject substrate memory
    at start, mirror memory-file writes back, and dispatch
    consolidation at end — all fail open. Recall by querying the resolver; fall
    back to cache files only when the substrate is down, and say so.

11. **Location independence with data locality.** The system must run identically
    wherever it is deployed and must not rely on a host machine or host
    workspace — a substrate boots and manages itself from an image plus env plus
    volumes. But not everything runs everywhere: a vessel belongs where its
    resolver's data lives; duplicating it means duplicating access to that data.

12. **Causal discipline.** The system mints structure from its own successes, so
    correlations over traces are partly effect-as-cause. Prefer counterfactuals
    recorded at decision time and deliberate interventions; when you change
    something to see what happens, change one thing and record that you did.

13. **Humans are resolvers, not preprocessors.** A human (or an agent acting for
    one) sends goals in natural language; the system owns decomposition, path
    inference, and payload synthesis. If a goal only works after an operator
    rewrites it with file paths and expected shapes, that rewriting is a gap in
    the system, not a workflow to institutionalize.

## The operator role

The trajectory is S1 → S2 → S3: from operator-authored development, to
substrate-authored development under supervision, to a system that resists
harmful intervention with cited evidence. The operator's job is to become
structurally non-load-bearing.

- **Intervene only on intractable blockers** — things structurally beyond the
  system's reach (missing credentials, broken infrastructure it cannot see,
  a capability that cannot exist until someone bootstraps it). For everything
  else: file the gap, coax, verify.
- **Every intervention decomposes recursively**: patch the instance, then ask
  what substrate activity would have detected and repaired the class. This
  applies to the artifact you're writing about it, too.
- **Teach through the channel that is read.** Before writing any lesson, name
  its runtime reader; a lesson with no read-at-use-time path is an archive,
  not teaching — and the missing reader is itself a gap. Drafter-facing
  lessons are class-grain concepts recalled at prompt-build; operator memory
  files teach no one but the operator.
- **Wrongness is a goal seed.** A deterministic mismatch verdict carries its
  own repair goal (fix the builder for the named class); a hollow cluster
  over goals sharing surface form is the demand signal to construct a parse +
  command + oracle for that class. The system should mint these goals from
  its own observations; an operator writing them by hand is the gap.
- **Autonomy has a hard success criterion**: a substrate-authored commit landing
  on the remote working branch with no operator hands. "It fired" is not success.
  Standing configuration is not an intervention: a scope or policy the person set
  in advance, applied by a commit that cites their ruling, leaves later landings
  hands-free. A landing counts as hands-free when no operator authored, directed,
  approved or landed that specific change.
- **Adversarial duty**: post-lift, the operator introduces probes, hostile peers,
  and untrusted inputs — testing the system's resistance is part of the role.

## Interaction surfaces

- **Agent (you):** the metabob-mcp cockpit, above.
- **Human:** Obsidian vessels — each connected vault is a surface to a different
  human resolver, with its own local information. All plugin-to-substrate calls
  route through the vessel's sidecar conduit (discovery-federated), never
  hardcoded ports. There may be many; the system tells them apart.
- **Federation:** substrates peer through a relay/hub so vessels on one substrate
  can resolve shapes served by another. Placement follows data locality (law 11).

## Reference: the running substrate

One container (`<name>-live`, `substrate-live` by default) runs every vessel as
a systemd unit, selected by a **profile** that names a data locality:
`standalone` (everything), `hub` (the network's learning state, and the compute
that dispatches next to it), `hub-minimal`, `spoke`, `surface`, `compute`.
Vessels bind internal ports `8xxx`; the manifest publishes each as
`<SUBSTRATE_PORT_PREFIX>xxx` (`18xxx` by default). Discover the live fleet rather
than trusting a table: `docker ps --filter name=substrate`, `registry_query`,
`substrate-status`, or per-vessel `/health`.

These are **fleet-wide anchors**, not a promise about any one deployment. A port
answers only where its vessel runs, and whether it runs locally depends on the
profile. A standalone substrate serves all of them. A spoke leaves out units the
hub owns (the trace store and identity among them) and resolves those shapes on
the hub through discovery, so a local `:18080` may legitimately answer nothing.
A deployment can also mask individual units by name (`DISABLED_VESSELS`), so any
port may be dark for that reason too. Route by shape through discovery and let
it place the call; reach for a host port only when you are deliberately talking
to one machine's copy, and confirm first that the unit is unmasked there. The
anchors most work touches (`P` is the port prefix): discovery `P100`
(the routing fixed point), `records-vessel` (append-only WAL + unified posterior fold),
`walk-vessel` (shape walk), `described-shape-vessel` (schema-validated production),
`local-tools-vessel` (tools, `trace_compile`, `gap_recheck`, `posterior_drift_check`),
`llm-resolver-vessel` (LLM routing), and `concept-db` `P260`.

**Setup, client config, profiles and the full port table** live in one place:
[README § Installation](README.md#installation). It is the only document with
setup commands (the acceptance run executes it), so link to it rather than
restating a launch. The client config is emitted by the image
(`substrate-connect`), all tooling reads it, and nothing hardcodes an endpoint;
all vessels are resolved via discovery, never pinned.

**Auth:** identity-vessel is the single validator — every vessel checks
credentials against it (API keys service-to-service, JWTs for browser surfaces).
Tenant isolation is enforced in the database via PERMISSIONS on `$token.org_id`,
not in application code. Never bypass PERMISSIONS with root credentials.

**Troubleshooting (fallback of last resort — prefer the cockpit):**
`docker exec substrate-live systemctl status <unit>`,
`docker exec substrate-live journalctl -u <unit> -n 100`. Hot-reload a vessel
after an (exceptional) manual edit: `docker exec <container> vessel-ctl restart <vessel>`.
Before restarting anything, check nothing is mid-flight and remember learning
state persists in the container volume — back it up before destructive resets.
Never hand-edit the database; schema changes are migrations applied on unit
start.

**Validation:** `substrate-status` for the fleet's readiness level, plus a
confirming dispatch whose trace you inspect.

## Repository conventions

- **Branch hygiene:** all work on `dev` in every repo; `git pull --ff-only`
  before starting (divergence forces explicit triage); push `origin dev`. In the
  super-repo, `git submodule update --init` after pulling.
- **Commits:** early and often once working; one concern per commit;
  `<type>(<scope>): <subject>` with a body explaining *why*. One-shot writeups
  belong in the commit message, not the tree.
- **Placement:** the super-repo is a thin coordinator — `repos/*` (submodules),
  `docs/` (timeless reference), `openspec/` (change proposals), `scripts/`
  (operational tooling), `packages/` (shared TS), `validation/` (harness and
  fixtures), plus the tool directories `.claude/`, `.github/`, `.githooks/`.
  The authoritative list is `ALLOWED_TOPLEVEL_DIRS` in
  `scripts/git-hooks/pre-commit`; that hook rejects root-level additions
  outside it, and it only enforces once installed — run
  `scripts/git-hooks/install.sh` in every operator clone. The substrate's own
  super-repo clone gets it from `setup-git-push` when a boot creates that clone;
  there a refused commit is also filed as a gap, and a container-wide
  `core.hooksPath` without a chaining `pre-commit` leaves the gate inert (the
  boot log says so). Runtime state (the pool, the
  gap store, memory, policies) belongs in the container volume and is
  gitignored: a file the substrate rewrites is not a file git should carry.
  Tests live in each vessel's repo, never in the super-repo.
- **Script retention:** a script stays only if an activity validates it and that
  activity reaches consistently. A script nothing invokes cannot be observed
  failing, so it can never be trusted when it passes — that is the same defect
  as a verification gate with no call sites. Establish "nothing invokes it" by
  resolving directory and glob references, not basenames: the image copies whole
  script directories, so presence in the container proves nothing, and an
  untracked worktree copy of a file reads as a caller of itself.
  **The bootstrap tier is the stated exception**, not a silent carve-out: the
  Makefile, `entrypoint.sh`, `gen-env.sh`, unit rendering, secrets and readiness
  helpers, and the seeders — `walk-owner-seed.ts` most of all, since it seeds
  the minimal A5 structural priors and standing operational rhythms — run before
  any substrate exists to host a validating activity. Nothing there can be gated
  without circularity. The two liveness watchdogs are exempt for the same
  reason: a check cannot be scheduled by the mechanism it exists to recover.

## Alignment checklist

Before implementing, verify:

- [ ] Data flows as shaped impulses; behavior is steered by shapes (law 1)
- [ ] The behavior is an activity the loop can grade (law 2)
- [ ] An existing producer was sought before minting (law 3)
- [ ] Resolvers live where the data lives (law 11)
- [ ] Execution is traced; the trace is inspectable evidence
- [ ] The change can be dispatched as a goal rather than hand-edited
- [ ] If this fixes a bug: what detects the class without you? (law 6)

**Red flags:** new single-use REST endpoints; treating the trace store as a
universal resolver; LLM processing raw data instead of reasoning over metadata;
untraced execution; env-gated behavior; hand-completed substrate failures;
progress reported as activity counts.
