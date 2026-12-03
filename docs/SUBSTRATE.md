# Substrate System Overview (Gen-2)

Substrate is an open, orthogonal representation and learning loop over four primitives:

- **Impulse:** A typed causal row stored in `records-vessel`'s append-only WAL (`shape`, `id`, `seq`, `t`, `writer`, `role`, `input_refs`).
- **Pointer / Shape:** A structural descriptor resolved dynamically through `discovery-vessel` (`POST /resolve`) without hardcoded service addresses.
- **Resolver:** A pure or bounded-effect handler implementing a declared shape (`shape_inputs`, `shape_answers`, `shape_consumes`).
- **Vessel:** An independently deployed systemd service registering its shapes with `discovery-vessel`.

## Learning & Execution Loop

1. **Floor (Deliberation):** `described-shape-vessel` assembles budgeted context + `conceptSearch` priors and invokes `llm-resolver-vessel` to emit multi-step `request.calls` (`1..6` steps executed by `RUN/ephemeral`).
2. **Middle (Reuse & Recall):** Semantic/relational memory in `concept-db` (`vessel_construction_pattern`, `failure_mode_taxonomy`, `rejected_approach`) and `ψ(s, a)` forward reachability guide move selection.
3. **Ceiling (Habit Compilation):** `trace_compile` distills recurring closed episodes into zero-LLM `activity_template`s (`offer_at: 2`), executed directly by `walk-vessel` in a single `RUN/<template>` step.
4. **Replay & Stability:** Every `selection` records `posts_seq`; `records-vessel` `verifySelections` (`V1`) refolds exact `Beta(α, β)` posteriors with `0` mismatches even under `k`-slot disjoint concurrency (`stall_rule.max_concurrent`).

See [`docs/architecture/IMPULSE_ACTIVITY_FOUNDATION.md`](architecture/IMPULSE_ACTIVITY_FOUNDATION.md) and [`docs/theory/SUBSTRATE_AS_REPRESENTATION.md`](theory/SUBSTRATE_AS_REPRESENTATION.md) for the mathematical foundations.
