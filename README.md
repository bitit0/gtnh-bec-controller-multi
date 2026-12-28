# GT:NH BEC Controller (Multi-Array Edition)

Multi-array OpenComputers controller for the GT:NH Bose-Einstein Condensate (BEC) line, based on [Armisael5/gtnh-bec-controller](https://github.com/Armisael5/gtnh-bec-controller).

Supports **1 to 16+ Observation Arrays (16 IO Nodes each)** running **different recipes concurrently** with **zero config files** when each Observation Array slice is built with its own Maxwell Gate, ME Toggle Bus, and OC Redstone I/O.

## Features
- **Concurrent Multi-Array Recipes (Non-Blocking Condensate Parking):** Non-blocking per-array state machine (`IDLE` → `STARTING` → `WAITING_CONDENSATE` → `CRAFTING` → `FINISHING`) with per-array error isolation. Recipes drain out of the single Input Subnet immediately into an idle Observation Array (parked safely at `0%` with 0 nanites and closed Maxwell Gate if condensate is still entangling), eliminating head-of-line blocking so subsequent recipes whose condensate is already ready run immediately.
- **1 Shared Pending + 1 Shared Input Subnet:** Unchanged from the original build. Only enables the starting array's IO Nodes, disables them as they report `hasWork()`, confirms the Input Subnet is empty, and returns the transfer cell immediately while earlier arrays keep crafting.
- **Per-Array Maxwell Gates (`bec_diode`) + Condensate Reservation:** Each Observation Array has its own Maxwell Gate on the right BEC hatch (preventing contaminant slowdowns/voids). Shared `bec_storage` checks subtract remaining unconsumed condensate across all active arrays (`getRequiredCondensate() - getConsumedCondensate()`).
- **ME Toggle Bus Nanite Router (Always 10 Patterns `"1"`–`"10"`):** Uses 1 Dual Interface (Blocking Mode **OFF**, Fake Crafting Card) pushing into a controllerless ad-hoc Nanite Routing Subnet with 1 ME Toggle Bus + 1 OC Redstone I/O per Observation Array.
- **Hybrid Dynamic + SRTF Pipelined Nanite Allocation:** Supports both pure-tier patterns and mixed-tier filler patterns (e.g., `1× T4 + 15,360× T6` or stacked T8/T9/T10). Tiers below `pipelineMinTier` (default **T1–T7**) dynamically split & rebalance when contested and top up in-place; scarce endgame tiers `>= pipelineMinTier` (default **T8–T10**) use **Shortest Remaining Time First (SRTF) pipelining** with no splitting (giving 100% of available stock to the lowest-remaining-work array, preempting slower peers cleanly, and handing off immediately on tier exit). Configurable via `pipelineMinTier` in `/home/config.cfg`.
- **Zero-Config Auto-Discovery:** Probes all Redstone I/Os using a waiting Tier-1 craft job to auto-map each array's Toggle Bus Redstone I/O, its 16 `bec_io_node`s (`getAvailableNanites()`), both `me_interface`s, `inputRedstone`, and pairs each array with its closest `bec_diode` via `getCoordinates()`. Cached in `/home/data.cache` and automatically re-probed whenever you paste a new slice and reboot while idle.

## Hardware Architecture
1. **Shared Central Hub (never duplicated):**
   - **Pending Subnet (Black):** Unchanged from original README (2 IO Ports, hulls, conveyors, Item Detector, 1 Input Redstone I/O, unmultiplied pattern interfaces + OC Adapters).
   - **Single Input Subnet (Magenta):** 1 ME Interface (+ OC Adapter), 2 ME Drives, scaled ME Controller + Wireless Hubs (~17 channels/slice with 1 OC P2P per slice).
   - **Shared BEC Core (Left Network):** 1 Entangler + 1 Containment Field (`bec_storage` + OC Adapter) wired to the Left BEC Hatch of every Maxwell Gate (Passive Mode recommended).
   - **Shared Nanite Core:** Neutronium ME Controller (+ OC Adapter), partitioned 16384k Cell (`307,200 × N`), 64k+ Crafting Storage + Co-Processor, 1 Dual Interface (10 patterns `"1"`–`"10"`, Blocking Mode **OFF**, Fake Crafting Card, sized `min(30720, floor(total_main_nanites / N))`), 1 Routing ME Interface (+ OC Adapter), 1 OC Transposer between Return IO Port (`Cell → Net`) and Extraction IO Port (`Net → Cell`, slot-12 dummy cell, **no** ME Controller on the Routing Subnet), powered via 1 Quartz Fiber.
2. **Copy-Pastable Slice (1 per Observation Array, up to 16×):**
   - 1 Observation Array + 16 IO Nodes (with ASIBs + OC Adapters).
   - 1 Maxwell Gate (`bec_diode` + OC Adapter) built closest to this Observation Array (Right BEC Hatch → this Observation Array; Left BEC Hatch → Shared Containment Field).
   - 1 Bidirectional Storage Bus on the Observation Array's Nanite Containment Bus → **1 Normal ME Toggle Bus** (not Inverted) wired to the Nanite Routing AE2 Glass Cable trunk → **1 OC Redstone I/O** directly touching the Toggle Bus.

## Installation
Copy `bec_controller.lua` to `/home/bec_controller.lua` on your OpenComputers Tier 4 Server (with Creative Component Bus) and run `/home/bec_controller.lua` while all Observation Arrays are idle.

*(Optional: drop `arrays.cfg` into `/home/arrays.cfg` only if you want manual UUID/bundled-cable overrides.)*
