# Live Self-Development

The substrate develops its own vessels through the same causal walk it uses for every other ask:

1. **Detection:** Deterministic detectors (`walk_failure_detect`, `target_watch`, `surface_watch`, `posterior_drift_check`, `walk_trees_reclaim`) emit walkable `gap` rows on `records-vessel`. When a vessel returns D2.1 HTTP `200` `{ error, unserved: "<cap>" }`, `records-vessel` attributes `blames: "callee"`, `walk_failure_detect` opens a walkable gap naming `vessel_id` and `unserved`, and blocked downstream roots wait quietly until `{ role: "detector", served: "<cap>" }` arrives.
2. **Localization & Authoring:** `walk-vessel` holds an unbroken `RootLease` across `gap_id` updates and `produce`/`call` turns, batching `1..6` tool calls per `RUN/ephemeral` step (`git_worktree`, `fs_read`, `fs_edit`, `fs_write`, `git_commit`, `git_diff`) with `conceptSearch` priors injected automatically into `reads`.
3. **Verification & Landing:** `git_diff` runs repository typecheck and test suites; `land_verdict` grades the diff (`r: 1`); `git_land` pushes to `origin/dev`; `gap_recheck` writes counterfactual `gapObservation`.
4. **Live Convergence:** `substrate-pull-sync` pulls `origin/dev`, restarts affected units, and records an owner `infra_window` row. Boundary transducers verify capabilities by live execution and emit `{ role: "detector", served }`, waking blocked downstream roots to bind via compiled `activity_template` habits.
