# Substrate Glossary (Gen-2)

- **Activity Template (`activity_template`):** A zero-LLM multi-step call chain compiled deterministically by `trace_compile` from recurring closed episodes (`sig.in -> calls -> sig.out`).
- **Bound Shape (`boundShape`):** An external HTTP, TCP, or CLI capability discovered, probed, and registered onto `discovery-vessel` by `horizon-vessel`.
- **Capability Wakeup (`unserved` / `served`):** A D2.1 HTTP `200` `{ error, unserved }` failure holds blocked roots out of stall churn until a detector verifies the capability live and emits `{ role: "detector", served }`.
- **Concept (`concept-db`):** A typed semantic/relational memory node (`conceptSearch`, `concept_write` / `concept_create_write`, `conceptLink_write` / `concept_link_write`).
- **Conflict Key (`conflictKey`):** Disjoint concurrency partition (`repo:`, `target:`, `gap:`, `root:`) allowing `walk-vessel` to run up to `stall_rule.max_concurrent` non-overlapping roots in parallel while keeping `selection` draws serialized (`V1 = 0`).
- **Exposure (`exposure`):** A WAL row emitted by `human-surface-vessel` recording which row IDs settled in a signed-in human's viewport (`>= 50%` visible).
- **Gap (`gap`):** A detector-authored WAL row describing an observed discrepancy; closed only after effect verification (`gapObservation`).
- **Impulse / WAL Row:** An immutable JSON record in `records-vessel` carrying `shape`, `id`, `seq`, `t`, `writer`, `role`, and `input_refs`.
- **Root Lease (`RootLease`):** Per-slot continuity lock keeping `walk-vessel` on one episode across `gap_id` updates and `produce`/`call` turns until completion, budget expiry, or preemption.
- **V1 (`verifySelections`):** Deterministic replay audit verifying every `selection`'s recorded `Beta(α, β)` posteriors match a cold fold at `posts_seq` (`0` mismatches).
