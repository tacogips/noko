# Noko GUI Visual Design System & Bento Console (`noko-app`)

This document defines the visual language, spatial architecture, color and surface token system, micro-visualization grammar, and per-view UI layout for **`noko-app`**, the native GPU-accelerated Rust desktop application built on GPUI (`design-docs/specs/design-gpui-desktop.md`).

> **Scope & Integration**: This specification governs the visual and interaction design of `crates/desktop/noko-desktop`. It preserves 100% of the runtime isolation, security boundaries, `D12`/`D14`/`D16`/`D18`/`D20`/`D23`/`D27`/`D28`/`D29` feature inventory, and Lean 4 state-machine invariants defined in `design-docs/specs/design-gpui-desktop.md`.

---

## 1. Aesthetic Direction: Luminous Porcelain & Ambient Telemetry

Noko's GUI rejects dense, dark-gray enterprise chrome and spreadsheet-style dashboards in favor of a **calm, high-craft tactile instrument panel**:

1. **Porcelain Canvas with Ambient Radial Aura**:
   - The base canvas uses a warm-cool soft porcelain surface (`#F4F6F9` in Light; `#0C0F14` in Dark; token `bg.canvas`) that recedes behind crisp elevated cards (`#FFFFFF` in Light; `#151A22` in Dark; token `bg.surface`).
   - A single, low-frequency **ambient radial glow** sits behind the upper telemetry grid, subtly shifting hue with fleet state (sky-cyan when healthy and active, emerald when autonomous merge/checks are green, soft amber when a step enters watchdog grace, coral-rose on stalled/failed attention).
   - One **hero focus tile** floats directly over the aura with a **frosted translucent glass surface**, crisp hairline border, and inverted white foreground—anchoring the eye without shouting.
2. **Generous Geometry, Strict Circular/Oval Controls & Borderless Elevation**:
   - Primary bento tiles use uniform `22px`–`24px` radii with `14px` gutters and **borderless tonal elevation** (soft porcelain contrast + whisper-soft shadows; zero superfluous `1px` hairlines or grid rules around cards, pills, or nodes).
   - **Every button and icon badge** across the entire application uses strictly **circular (`1:1` `rounded_full`) or oval/pill (`9999px`) geometry** — never mixed with square or rounded-square icon chips.
   - Every summary tile carries a signature **`28px` circular drill-down button (`↗`)** in its top-right corner (ink-black fill with white arrow on white tiles; frosted-white fill with dark arrow on the translucent focus tile), establishing an immediate, consistent affordance from glanceable overview to deep operator view.
   - **Translucent Canvas Overlays**: Floating controls and overlays positioned over the Workflow Studio DAG canvas (circular pan/zoom/reset controls and the bottom-right Minimap / `Show map` pill) render **translucent by default (`opacity 0.42–0.48`)** and transition cleanly to **fully opaque (`opacity 1.0`) on mouse-over** so the canvas stays unobstructed.
3. **High-Contrast Typographic Hierarchy (`tabular-nums`)**:
   - Hero titles pair a bold ink-black primary noun with a light slate temporal/scope qualifier (e.g., **`Noko`** `today`, **`Workflows`** `default`).
   - Primary KPIs render as oversized crisp numerals (`48px`–`56px`) with muted denominators/units (`86` `/100`, `14` `running`, `42k` `tok`), strictly using tabular figures (`tnum`) so live 16ms telemetry updates never jitter horizontally.
4. **Serene Upper Telemetry + Chromatic Lower Live Deck**:
   - The upper Bento grid maintains calm porcelain discipline for rapid quantitative scanning.
   - The lower-right **"Live Cards" deck** introduces curated, saturated vertical gradient cards (emerald, magenta-berry, ocean-cyan, warm-amber) representing live Bots, active Workflows, and running Drones—giving instant peripheral recognition of what is alive right now.

---

## 2. Design Token System (Light & Dark Parity)

All colors, radii, spacing, and typography live in `crates/desktop/noko-desktop/src/theme/tokens.rs` and switch reactively with `appearance-settings.json` (`light | dark | system`).

### 2.1 Surfaces, Borders, and Ink

| Token | Light Mode (Default Signature) | Dark Mode | Usage |
|---|---|---|---|
| `bg.canvas` | `#F4F6F9` | `#0C0F14` | Root window background behind Bento grid |
| `bg.surface` | `#FFFFFF` | `#151A22` | Standard Bento metric tiles, history panel, drawers |
| `bg.surface.subtle` | `#EEF1F6` | `#1C222D` | Inactive filter pills, secondary containers |
| `bg.glass.focus` | `rgba(56, 138, 224, 0.52)` + blur | `rgba(56, 138, 224, 0.28)` + blur | Highlighted active focus tile over ambient aura |
| `bg.pill.active` | `#111317` | `#F3F5F8` | Active top segmented nav pill, active `↗` drill-down |
| `border.hairline` | `rgba(17, 19, 23, 0.06)` | `rgba(255, 255, 255, 0.08)` | Subtle card outline and divider hairlines |
| `border.glass` | `rgba(255, 255, 255, 0.65)` | `rgba(255, 255, 255, 0.18)` | Rim highlight on frosted focus tile & Ask drawer |
| `ink.primary` | `#111317` | `#F2F4F8` | Primary headings, KPI numbers, active labels |
| `ink.secondary` | `#6B7280` | `#94A3B8` | Secondary title words (`today`), units, captions |
| `ink.muted` | `#9CA3AF` | `#64748B` | Axis ticks, denominators (`/100`), timestamps |
| `ink.inverse` | `#FFFFFF` | `#0C0F14` | Text/icons on active ink pills and focus glass tile |

### 2.2 Ambient Aura & Semantic Accents

| Semantic Role | Primary Hue | Ambient Radial Aura | Live Card Gradient Pair |
|---|---|---|---|
| **Active / Healthy Flow** | `#2E90FA` (Sky Blue) | `rgba(56, 189, 248, 0.34) -> transparent` | `#22D3EE -> #2563EB` (Ocean Wave) |
| **Autonomous / Passing** | `#16A34A` (Emerald) | `rgba(74, 222, 128, 0.28) -> transparent` | `#4ADE80 -> #16A34A` (Forest Canopy) |
| **High-Throughput Agent** | `#DB2777` (Berry Magenta) | `rgba(236, 72, 153, 0.24) -> transparent` | `#EC4899 -> #831843` (Dot-Matrix Pulse) |
| **Watchdog Grace / Warn** | `#D97706` (Warm Amber) | `rgba(251, 191, 36, 0.28) -> transparent` | `#F59E0B -> #92400E` (Warm Horizon) |
| **Stalled / Failed** | `#DC2626` (Signal Coral) | `rgba(248, 113, 113, 0.28) -> transparent` | `#F87171 -> #991B1B` (Alert Ember) |

### 2.3 Geometry, Elevation & Typography Scale

- **Corner Radii**: `card = 22px`, `live_card = 20px`, `panel = 24px`, `pill = 9999px`, `icon_chip = 12px`, `input = 14px`.
- **Spacing Grid**: `4px` base unit; `14px` Bento grid gutter; `18px`–`20px` internal card padding; `24px` outer window margin.
- **Shadows (Light Mode)**: `0 8px 24px rgba(15, 23, 42, 0.04), 0 1px 2px rgba(15, 23, 42, 0.03)` on cards; crisp zero-blur hairline border in Dark Mode.
- **Typography**: System geometric sans (`SF Pro Display` / `Inter`) + monospace (`SF Mono` / `JetBrains Mono`) for session IDs, SHA-256 digests, and streaming logs; `tabular-nums` enabled globally on all numeric telemetry.

---

## 3. Window Frame & Adaptive Navigation Architecture

Rather than permanently consuming `240px` with a heavy dark left sidebar, `noko-app` uses a **floating top-bar primary shell** with an optional collapsible rail for power users (`Cmd/Ctrl+\`):

```
+--------------------------------------------------------------------------------------------------+
| [ :: Noko ]          ( Today )  ( Workflows )  ( Bots )  ( Plugins )  ( More v )    (+) (o) (Q) [D default·Local] |
+--------------------------------------------------------------------------------------------------+
|                                                                                                  |
|  Noko today                                                                                      |
|  ( default )  ( team.a )  ( All Remotes )                                                        |
|  +3 completed · Fleet score healthy · 0 stalled                                                  |
|                                                                                                  |
|  +-------------------+  +-------------------+  +-------------------+  +-------------------+      |
|  |  86 /100   .--.   |  | [~]           (/) |  | [o]           (/) |  | [c]           (/) |      |
|  |           /  o \  |  | Active runs       |  | Watchdog uptime   |  | Autonomy pool     |      |
|  |           '----'  |  | 14 active  o--o-O |  | 12h 35m   ..||lll |  | 78 %       oooo*  |      |
|  +-------------------+  +-------------------+  +-------------------+  +-------------------+      |
|    (Hero KPI + Dial)      (Frosted Focus)         (White Tile)           (White Tile)            |
|                                                                                                  |
|  +---------------+ +---------------+ +---------------+ +---------------+ +---------------+       |
|  | [*]       (/) | | [v]       (/) | | [d]       (/) | | [b]       (/) | | [p]       (/) |       |
|  | Token budget  | | Merge queue   | | Cache hit     | | Bots waiting  | | Plugins live  |       |
|  | 42k  [Normal] | | 2.4m   [+12s] | | 64 %    /\/\/ | | 12 today  ~~~ | | 8 active .:*  |       |
|  +---------------+ +---------------+ +---------------+ +---------------+ +---------------+       |
|                                                                                                  |
|  +----------------------------------------------+  +------------------------------------------+  |
|  | Run & Watchdog history    (24h) (7d) (30d)   |  | Live cards    8 live now             (/) |  |
|  |                                              |  | +--------+ +--------+ +--------+ +-----+ |  |
|  |   --   --       --            [ 42 runs   ]  |  | | PR Bot | | Token  | | Sync   | | QA  | |  |
|  |   |    |   --   |    --   --  [ +18% vs   ]  |  | | Green  | | Berry  | | Cyan   | | Amb | |  |
|  |   |    |   |    |    |    |   [ last wk   ]  |  | | Wave   | | Matrix | | Curves | | Bar | |  |
|  +----------------------------------------------+  +------------------------------------------+  |
+--------------------------------------------------------------------------------------------------+
```

### 3.1 Top Bar Anatomy (`56px` height)

- **Left — Brand Anchor**: Minimal 4-dot geometric Noko glyph + `Noko` wordmark (clicks return to `Today` / `OpsDeck`).
- **Center — Segmented Pill Navigation**:
  - Primary pills: **`Today`** (`OpsDeck`), **`Workflows`**, **`Bots`**, **`Plugins`**, **`More`** (opens clean popover for `Sessions & Watchdog`, `Tasks & Routines`, `Models & Remotes`, `Settings`).
  - Full `Cmd/Ctrl+1..8` shortcuts and the `WorkspaceShell` 64-entry back/forward history remain active.
  - When a user drills into a deep workspace (e.g., Workflow Studio DAG or Session Trace), a subtle **breadcrumb pill** replaces the scope chips (`Workflows / release-pipeline / Run #42`) with a one-click back arrow.
- **Right — Utility Cluster**:
  - **`+` Quick Action** (`32px` circle): Run workflow, create bot, or import package.
  - **Watchdog Alert Bell** (`32px` circle): Displays a subtle amber/coral dot when any step is in grace window or stalled; clicks jump straight to `WatchdogMonitor`.
  - **Search / Command Palette** (`32px` circle, `Cmd/Ctrl+K`): Instant jump to any workflow, session, bot, plugin command, or remote.
  - **Ask Noko Toggle** (`Cmd/Ctrl+J`): Slides in the frosted-glass right-side conversational drawer without reflowing the top bar.
  - **Profile & Connection Chip**: Avatar monogram circle + two-line compact label (`default` / `Local` or `Direct: prod.example.com`). Clicking opens the Profile (`ProfileName::parse_strict`) + `DesktopConnectionMode` + `ActiveRemoteFilter` popover.

---

## 4. Bento Landing View (`Today` / `OpsDeck`) Component Grammar

### 4.1 Hero Strip (2-Column Header + Asymmetric Metric Row)

1. **Left Anchor — Fleet Health Index + Semicircular Gauge**:
   - **Scope Pills**: Horizontal pill bar directly below the `Noko today` title switching `ActiveRemoteFilter` (`Local`, paired remotes, `All Remotes`) or active profile quick-switch.
   - **Delta Caption**: Single line summarizing fleet momentum (`+3 completed · 0 stalled · Watchdog active`).
   - **Oversized KPI (`86 /100`)**: Composite Fleet Health Score (weighted from recent run pass rate, watchdog stall-free ratio, and daemon/plugin liveness).
   - **Semicircular Arc Gauge (`gpui::canvas`)**: 180-degree tick-marked track with smooth arc fill and crisp needle + hollow pivot ring, labeled `Fleet index` underneath.
2. **Highlighted Frosted Focus Tile (Slot 1 of Top Row)**:
   - Positioned directly over the ambient radial glow (`bg.glass.focus` + `border.glass`).
   - Displays the **highest-priority live telemetry** (default: **Active Runs & Fanout Waves**; dynamically promotes **Watchdog Grace / Stalled Alert** with warm amber/coral aura if any step needs attention).
   - Inverted white typography, frosted circular `↗` button, and live horizontal step-progress rail at bottom-right.
3. **Standard Metric Tiles (Slots 2–3 Top Row + 5-Column Second Row)**:
   - Every tile strictly follows the **4-corner Bento Micro-Card contract**:
     - **Top-left**: `28px` soft-tinted icon badge.
     - **Top-right**: `30px` circular `↗` drill-down button routing to the owning view.
     - **Middle-left**: Concise metric title (`13px` medium, `ink.secondary`).
     - **Bottom-left**: Tabular primary value (`26px`–`30px` semibold, `ink.primary`) + inline muted unit.
     - **Bottom-right**: One bespoke **micro-visualization** (never more than 1 per tile):
       - **Watchdog Uptime / Active Window**: Rising micro-bar histogram (12 vertical pill bars).
       - **Autonomy Pool (`D29` `monja` queue)**: 5-dot phase indicator (`oooo*` showing queued -> claimed -> reviewing -> integrating -> merged).
       - **Token Budget (`maxTotalTokens`)**: Soft tinted semantic pill (`Normal` / `72% cap` / `Near limit`).
       - **Merge Queue Latency**: Soft blue delta pill (`-12s` / `+4s`).
       - **Cache / Verification Pass Rate**: Minimal 2px Bezier sparkline (`gpui::canvas`).
       - **Bots Waiting (`Needs you`)**: Minimal pulse-wave / arch rhythm graphic.
       - **Plugins & Event Sources**: Scatter-dot liveness constellation (one dot per active plugin/source).

### 4.2 Bottom Split Workspace

1. **Bottom-Left (~55%): Stem-and-Cap Analytical History Card**:
   - **Title & Subtitle**: e.g., `Execution & Watchdog history` / `Completed runs & stalls by hour`.
   - **Top-Right Pill Timeframe Toggle**: `( 24h ) ( 7d ) ( 30d )` with crisp ink border on the active pill.
   - **Chart Grammar (`gpui::canvas`)**:
     - Ultra-light horizontal guide lines (`border.hairline`), muted left Y-axis ticks.
     - Each time bucket renders as a **hairline vertical stem** topped by a crisp `10px` horizontal ink cap (completed runs) plus an optional stacked warm-amber/coral floating cap when watchdog nudges or stalls occurred in that bucket.
     - Hovering any stem snaps a **frosted floating callout pill** (`42 runs · +18% vs prior`) with zero chart jitter.
2. **Bottom-Right (~45%): Vibrant "Live Cards" Deck**:
   - **Header**: `Live cards` + muted live count (`8 live now`) + top-right circular `↗` button (expands to full Bots / Active Sessions grid).
   - **Horizontal Scrollable Portrait Cards (`148px x 196px`, `20px` radius)**:
     - Represents pinned or currently active **Bots**, **Daemon Workflows**, **Autonomous Drones (`D27`)**, or **Pinned Plugins**.
     - Each card carries a **curated chromatic gradient** and a **purpose-built vector visual** in its center:
       - **Workflow / Drone Card (Emerald Canopy)**: Mini live DAG/area profile curve + step progress (`Step 4/6`) + bottom pill `Running`.
       - **AI Agent / Token Card (Berry Magenta)**: 8x8 luminous dot-matrix activity heatmap (bright yellow-white hotspots for active tool calls/tokens) + `1,240 tok/m` + bottom pill `Active`.
       - **Streaming Sync / Event Card (Ocean Cyan)**: Multi-layered translucent sine/area waveforms + event rate + bottom pill `Streaming`.
       - **Review / Merge Gate Card (Warm Amber / Olive)**: Horizon progress curve + gate verdict (`64% verified`) + bottom pill `Reviewing` or `Needs you`.
     - Clicking any Live Card opens its detail view (`BotDetail`, `SessionDetail`, or `PluginDetail`) immediately.

---

## 5. Applying the Design Language Across All 8 GPUI Views

Every deep view from `design-gpui-desktop.md` §4 inherits the exact same tokens, pill controls, `22px` cards, and `↗` drill-downs so the app feels unified from overview to low-level inspection:

| GPUI View (`design-gpui-desktop.md`) | Visual Adaptation in Luminous Porcelain System |
|---|---|
| **1. Workflows & Workflow Studio** | Filterable 3-column Bento catalog cards (scope/provenance pills, digest chip, `↗` open, circular play button). Studio canvas sits inside a full-bleed `24px` white/obsidian surface with subtle dot-grid, rounded pill DAG nodes, floating frosted-glass node inspector (including `stallRecovery` overrides), and a **toggleable bottom-right Canvas Minimap** (`196px x 128px`, `16px` radius) showing a scaled-down overview of all nodes/edges with a crisp `#2E90FA` viewport frame highlighting the currently visible region plus a one-click `Show map` / `Hide` pill toggle. |
| **2. Sessions & `D18` Watchdog Panel** | Top summary strip reuses 4 micro-cards (`State`, `Idle / Grace Gauge`, `Nudge Budget`, `Restart Budget`). Below: split DAG execution graph + ring-buffered monospace trace card. Guarded manual `Nudge` and `Handover Restart` buttons render as high-contrast ink pills that cleanly disable with muted tooltip explanations when `noko-runner` admission gates disallow them. |
| **3. Bots Board & Activity** | 5 vertical soft-porcelain columns (`Needs you`, `In progress`, `Waiting`, `Planned`, `Closed`) holding crisp white cards; `Needs you` permission approval cards carry a subtle coral/amber ambient left glow and explicit pill option buttons (`Approve` / `Decline`) that lock immediately on click. |
| **4. Ask Noko Drawer** | Right-docked `380px` frosted-glass overlay (`border.glass`) with context entity pills at top, clean message bubbles, collapsible monochrome tool-call cards, and **Confirmed Action Cards** styled as elevated tinted cards with live 24h expiry badge and ink `Confirm` / ghost `Dismiss` pills. |
| **5. Tasks, Events, Routines & Daemons** | Segmented sub-pill switcher (`Tasks` | `Routines` | `Events` | `Daemons`). Clean card rows with overlap-policy pills, next-fire countdowns, and `.env` readiness matrix showing strictly variable names + `Set` / `Unset` pills (never secret values). |
| **6. `herdr`-Style Plugins Manager (`D20`, `D23`)** | Unified search + filter pills (`All`, `Installed`, `Available`, `Linked`, `CLI`). Clean Bento plugin cards with platform/CLI badges, frosted **Download & Verify** modal showing live `Downloading -> Verifying SHA-256 -> Installed` pill stepper, and split Action/Command Runner + monospace log card. |
| **7. Models, Providers & Remotes** | Provider cards with passive health dot, custom model pills, and clean QR Pairing modal (`LocalHost` only) + Passkey Device Exchange card (`DirectServer`) showing the 8-char confirmation code in oversized spaced monospace (`ABCD · EFGH`). |
| **8. Settings** | Segmented pill tabs (`General`, `Connection`, `Plugins`, `Server`, `Workers`, `API Keys`, `Storage`) inside a single centered `24px` porcelain card with tactile pill switches and monotonic restriction callouts for `[plugin.exec]`. |

---

## 6. Motion, Accessibility & GPUI Performance Constraints

1. **Zero Main-Thread Blocking**: All gauges, sparklines, stem-and-cap charts, and dot-matrix heatmaps render directly in GPUI `canvas()` draw callbacks from pre-aggregated ring-buffered snapshots coalesced at `16ms` (`design-gpui-desktop.md` §2.2).
2. **Restrained, Purposeful Motion**:
   - Ambient radial aura transitions slowly (`450ms` ease-out) only on semantic fleet-state change—never strobing or pulsing continuously.
   - Segmented pill indicator and hover tooltips animate within `120ms`–`160ms`; full `prefers-reduced-motion` support disables transitions and replaces ambient blur with flat tinted hairlines.
3. **Accessibility & Contrast**:
   - All primary ink-on-surface and inverse-on-pill pairs enforce WCAG AA (`>= 4.5:1` body text, `>= 3:1` large KPIs and UI controls).
   - Every circular `↗` button, icon button, and Live Card has an explicit keyboard focus ring (`2px` `#2E90FA` offset ring), tooltip label, and full keyboard navigation (`Tab`, `Cmd/Ctrl+1..8`, `Cmd/Ctrl+K`, `Cmd/Ctrl+J`, `Esc`).
4. **D12 Hygiene**: Zero occurrences of legacy terminology (`gateway`, `riela`, `vemna`, `kaiba`) anywhere in UI labels, placeholders, tooltips, or empty states.

---

## 7. Implementation Mapping (`crates/desktop/noko-desktop`)

| Module Path | Responsibility |
|---|---|
| `crates/desktop/noko-desktop/src/theme/tokens.rs` | Light/Dark color, radius, spacing, elevation, and gradient token structs |
| `crates/desktop/noko-desktop/src/theme/aura.rs` | Fleet-state ambient radial glow painter and frosted focus surface helper |
| `crates/desktop/noko-desktop/src/components/bento_card.rs` | 4-corner Bento metric tile + circular `↗` drill-down button |
| `crates/desktop/noko-desktop/src/components/charts.rs` | GPUI `canvas()` primitives: semicircular arc gauge, sparkline, micro-bars, phase dots, stem-and-cap timeline, dot-matrix & wave Live Cards |
| `crates/desktop/noko-desktop/src/components/pill_nav.rs` | Top segmented pill bar, scope chips, utility circle buttons, and profile/connection popover |
| `crates/desktop/noko-desktop/src/views/ops_deck.rs` | `Today` Bento Command Deck integrating Hero Gauge, 8 Metric Tiles, History Card, and Live Cards deck |

---

## References

- `design-docs/specs/design-gpui-desktop.md` — Native GPUI runtime architecture, Tokio isolation, view inventory, and Lean 4 formal boundary
- `design-docs/specs/design-tui-bot-orchestrator.md` — `D28` TUI parity views and orchestrator controls
- `design-docs/specs/design-bot-drone-orchestration.md` — `D26`/`D27`/`D29` bot/drone supervision and autonomous task pool states
