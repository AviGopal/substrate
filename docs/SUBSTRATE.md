# Substrate System Overview

Substrate is an open representation and learning system over four primitives:

- **Impulse:** An immutable causal row stored in `records-vessel`'s append-only WAL carrying **shape**, **content** (in any form/format), and **exact provenance** (`input_refs` naming only the upstream impulses whose content was actually consumed).
- **Pointer / Shape:** A routing-and-reasoning key resolved dynamically through `discovery-vessel` (`POST /resolve`) without hardcoded service addresses. Shape names are arbitrary; purpose is learned empirically from downstream use.
- **Resolver:** A deterministic, external-boundary, or generative handler advertised on `discovery-vessel`.
- **Vessel:** An independently deployed systemd service registering its shapes with `discovery-vessel` where its data lives.

## Execution & Adaptation Loop

1. **Informed Selection Over the Activity Lattice:** From the impulses available in the current moment, `walk-vessel` selects the next step (leaf resolver, script/tool adapter, generative step, or earned activity) using empirical posteriors, reachability (`ψ`), and measured cost.
2. **Adaptation Over the Walk:** When data in the pool does not directly match what a consumer or objective requires, the walk selects, composes, or writes tools, scripts, and activities (`local-tools-vessel`, `horizon-vessel`, existing activities, generative steps via `described-shape-vessel` and `llm-resolver-vessel`) to bridge formats and shapes.
3. **Reuse, Compilation, & Graduation:** Semantic/relational memory in `concept-db` informs recall; `trace_compile` distills recurring settled provenance chains into reusable `activity_template`s; `horizon-vessel` binds external interfaces via `shape_bind`; and high-certainty seams graduate into programmatic `@vessel_id` resolvers.
4. **Replay & Causal Integrity:** Every `selection` records `posts_seq` and `records-vessel` `verifySelections` (`V1`) refolds exact `Beta(α, β)` posteriors with `0` mismatches.

See [`docs/architecture/IMPULSE_ACTIVITY_FOUNDATION.md`](architecture/IMPULSE_ACTIVITY_FOUNDATION.md) and [`docs/theory/SUBSTRATE_AS_REPRESENTATION.md`](theory/SUBSTRATE_AS_REPRESENTATION.md) for the mathematical foundations.
