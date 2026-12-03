# Human Surface (`human-surface-vessel`)

`human-surface-vessel` (`:8310`) is the declarative browser boundary between people and the substrate.

## Design Principles

- **Proxy Security Boundary:** The browser communicates only with `:8310`. `METABOB_API_KEY` never reaches the browser; person writes (`world_changed`, `outcome`, `land_verdict`, `human_input`, `exposure`) require a signed-in person session key validated by `identity-vessel`.
- **Declarative Views (`uiViewState` / `uiView_write`):** Regions (`landing`) render a bounded list of `record_read` and `uiQuestion` entries above which `Changes waiting on you` (`person_wait`) is always pinned. The walk adapts the layout at runtime through `uiView_write` with no rebuild.
- **Closed Perceptual Loop (`human_surface:ui_view`, `exposure`, `surface_watch`):**
  - The browser records viewport-settled `exposure` rows (`>= 50%` visible fraction) on the WAL.
  - `human_surface:ui_view` reports measured WAL exposure, human engagement (`outcome`, `uiAnswer`, `person_wait`), live `entry_reads` counts, and UI bundle `.source-digest` parity.
  - Standing rhythm `surface_watch` checks live `:8310` HTML/CSP/assets, `not_drawn` refusals, blind open-gap filters, and unrepresented learned shapes (`boundShape`, `activity_template`), opening and closing walkable `surface:perception:landing` gaps autonomously.
- **Bundle Parity:** `ui/dist/.source-digest` tracks `ui/src` hashes; `substrate-pull-sync` and vessel startup rebuild `ui/dist` whenever sources change.
