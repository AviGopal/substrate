# Substrate — Gen-2 Operational Guide

Substrate is a self-stabilizing, self-developing architecture built on four authored-durable primitives — **Impulse, Pointer/Shape, Resolver, Vessel** — and one append-only causal WAL (`records-vessel`). See [`docs/architecture/IMPULSE_ACTIVITY_FOUNDATION.md`](docs/architecture/IMPULSE_ACTIVITY_FOUNDATION.md), [`docs/architecture/SUBSTRATE_AS_SOFTWARE.md`](docs/architecture/SUBSTRATE_AS_SOFTWARE.md), [`docs/architecture/SUBSTRATE_AS_DYNAMICS.md`](docs/architecture/SUBSTRATE_AS_DYNAMICS.md), and [`docs/theory/SUBSTRATE_AS_REPRESENTATION.md`](docs/theory/SUBSTRATE_AS_REPRESENTATION.md) for the formal theory.

## Active Gen-2 Fleet

| Vessel | Role | Port |
|---|---|---|
| `discovery-vessel` | Shape registry & `/resolve` router (no vessel addresses hardcoded) | `8100` |
| `identity-vessel` | API-key credential validation & role stamping | `8101` |
| `records-vessel` | Append-only WAL, pure causal fold (`Beta(α, β)`, `ψ`, BOCPD, `V1`) | `8270` |
| `walk-vessel` | Bayesian policy walk (`PRODUCE`, `CALL`, `RUN/<tpl>`, `k`-slot disjoint concurrency) | `8280` |
| `described-shape-vessel` | Prompt assembly (`shape_schema`, `reads`, `keep_share`) & schema-gated production | `8281` |
| `llm-resolver-vessel` | Stateless model router (`llm_completion`, fallback policy) | `8240` |
| `local-tools-vessel` | Contained filesystem/git tools, `walk_failure_detect`, `trace_compile`, `gap_recheck` | `8250` |
| `concept-db` | Stateless-policy SurrealDB/HNSW semantic & relational memory (`conceptSearch`, `concept_write`, `conceptLink_write`) | `8260` |
| `horizon-vessel` | Deterministic external boundary transducer (`target_inspect`, `target_probe`, `shape_bind`, `target_watch`) | `8295` |
| `human-surface-vessel` | Minimalist declarative human surface (`uiViewState`, `uiView_write`, `uiQuestion`, `exposure`, `surface_watch`) | `8310` |

## Architectural Invariants

1. **Vocabulary-Zero Core:** `records-vessel/src`, `walk-vessel/src`, `described-shape-vessel/src`, `discovery-vessel/src`, and `local-tools-vessel/src/trace-compile.ts` carry zero domain nouns (`validation/scripts/vocabulary-zero.test.sh` must exit `0`).
2. **Kernel LOC Caps:** `records-vessel/src <= 1,400`, `walk-vessel/src <= 900` (`applicable.ts <= 260`), `described-shape-vessel/src <= 550`, `walk-owner-seed.ts <= 450`, `concept-db/src <= 2,000` (`< 200`/file), `horizon-vessel/src` `< 200`/file, `human-surface-vessel` (`src/` + `ui/src/`) `<= 3,500`.
3. **Bootstrap-Only Environment (Law 1):** Env vars carry only ports, endpoints, and keys. Behavioral tuning (channels, `stall_rule`, `credits`, `rhythm`, `shape_schema`, `renderPolicy`) lives exclusively in shaped WAL rows.
4. **Effect-Verified Autonomy:** Outputs are graded by downstream consumption (`outcome`, `gapObservation`, `land_verdict`, `exposure`). Changes land on `origin/dev` through `git_worktree -> git_commit -> git_diff -> land_verdict -> git_land` and converge live via `substrate-pull-sync`.
