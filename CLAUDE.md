# Substrate — Operational Guide

Guidance when working in this repository. This document is **timeless and behavioral**: it describes the architecture and conventions governing the system. Current state lives in the running substrate and is queried, not memorized.

Canonical theory:
- [`docs/architecture/IMPULSE_ACTIVITY_FOUNDATION.md`](docs/architecture/IMPULSE_ACTIVITY_FOUNDATION.md)
- [`docs/architecture/SUBSTRATE_AS_SOFTWARE.md`](docs/architecture/SUBSTRATE_AS_SOFTWARE.md)
- [`docs/architecture/SUBSTRATE_AS_DYNAMICS.md`](docs/architecture/SUBSTRATE_AS_DYNAMICS.md)
- [`docs/theory/SUBSTRATE_AS_REPRESENTATION.md`](docs/theory/SUBSTRATE_AS_REPRESENTATION.md)

## Active Fleet

All routing goes through `discovery-vessel` (never hardcode vessel endpoints). Ports below are internal container ports published via `<SUBSTRATE_PORT_PREFIX>xxx` in [`docker-compose.yml`](docker-compose.yml) and [`README.md#installation`](README.md#installation):

| Vessel | Role | Internal Port |
|---|---|---|
| `discovery-vessel` | Shape registry & `/resolve` router | `8100` |
| `identity-vessel` | API-key & JWT validation, role stamping | `8101` |
| `records-vessel` | Append-only causal WAL & pure posterior fold (`Beta(α, β)`, `ψ`, BOCPD, `V1`) | `8510` |
| `described-shape-vessel` | Prompt assembly & generative production over the open pool | `8520` |
| `walk-vessel` | Informed lattice selection over the current impulse pool | `8530` |
| `llm-resolver-vessel` | Stateless model router (`llm_completion`, failover, honest `served_model` & cost metadata) | `8220` |
| `local-tools-vessel` | Contained filesystem/git tools, `walk_failure_detect`, `trace_compile`, `posterior_drift_check`, `gap_recheck` | `8230` |
| `concept-db` | SurrealDB semantic & relational memory (`conceptSearch`, `concept_write`, `conceptLink_write`) | `8260` |
| `horizon-vessel` | External boundary transducer (`target_inspect`, `target_probe`, `shape_bind`, `target_watch`) | `8280` |
| `human-surface-vessel` | Declarative human surface (`uiViewState`, `uiView_write`, `uiQuestion`, `uiAnswer`, `exposure`, `surface_watch`) | `8310` |

## Architectural Laws & Invariants

1. **100% Lattice Execution & Shaped Visibility:** Active behavior and self-management run as activities over the lattice, and system state is visible as shaped impulses. Impulses carry **shape**, **content** (in any form/format), and **exact provenance** (`input_refs` naming only the upstream impulses whose content was actually used). Shape names are arbitrary; purpose is learned empirically from how content is produced and consumed.
2. **Adaptation Over the Walk:** When available shapes/formats do not match a consumer or goal, the walk selects, composes, or writes tools, scripts, and activities to bridge them. Traces record those exact chains so recurring patterns compress into reusable `activity_template`s, `boundShape`s, and graduated `@vessel_id` resolvers.
3. **Bootstrap-Only Environment (Law 1):** Env vars and the launch manifest ([`docker-compose.yml`](docker-compose.yml) + [`scripts/substrate/Makefile`](scripts/substrate/Makefile)) carry only identity, ports, endpoints, and secrets. Behavioral policy lives in shaped WAL impulses read at use time.
4. **No In-Code Spend Caps or Token Refusal Gates:** Never embed spend/token refusal walls into substrate code. Record honest `served_model`, token counts, and USD cost as metadata on impulses so lattice selection naturally favors earned zero-LLM and lower-cost alternatives.
5. **Effect-Verified Autonomy & Shared Ledger (Law 10):** Outputs are graded by downstream consumption and real outcomes (`outcome`, `gapObservation`, `land_verdict`, `exposure`). Changes land on `origin/dev` via `git_land` and converge through `substrate-pull-sync`. Coordinate across sessions through the `metabob-substrate` ledger (`get_problems`, `path_activity`, `record_finding`, `mark_complete`; fail open when the local substrate is stopped).
