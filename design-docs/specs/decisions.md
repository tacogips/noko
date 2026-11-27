# Architectural Decisions for noko

This ledger carries forward the binding architectural rulings established during the `riela` -> `vemna` port and records the pivot to **Rust + GPUI** in `noko` with complete **Lean 4** formal specifications.

## Binding Owner Decisions

| ID | Topic | Ruling |
|----|-------|--------|
| D1-D13 | Carried `riela`/`vemna` architecture rulings | Preserve upstream capabilities, security boundaries (no secret leakage, fail-closed redirects/write-retry, tier isolation, public-web IP guard, no `/note` kaiba namespace, env isolation in composition roots). Where earlier `vemna` decisions required Swift wire quirks, D15 and D17 supersede them. |
| D12 | No "gateway" in user-facing surface | User-facing CLI names, help text, error prose, docs, and Homebrew formula descriptions do not use the word "gateway". Each tool is exposed as its own `noko-*` command. |
| D14 (adapted for `noko`) | Binary and formula naming | Primary CLI binary is `noko`; companion binaries and Homebrew formulas use `noko-*` (e.g., `noko-gmail-reader`, `noko-notion-writer`, `noko-s3`, `noko-addon-worker`). Desktop app cask is `noko-app`. Environment variables use `NOKO_*` with optional legacy fallback where documented. |
| D15 (adapted for `noko`) | Rust-idiomatic feature parity; no Swift/Go backward compatibility required | `noko` targets **feature/capability parity and architectural improvements** over `riela` and `vemna`, NOT byte-for-byte or bug-for-bug compatibility with Swift `riela` or Go `vemna`. Use idiomatic Rust (`serde_json`, `tokio`, `rusqlite`/`sqlx`, `reqwest`, `clap`, `gpui`, strong enums/newtypes) rather than emulating Swift quirks (`swiftjson`, Foundation formatting, etc.). Drop unnecessary `riela` features and fix upstream weaknesses rather than porting them. |
| D16 | Apple macOS commands & Swift helper exception | For macOS-native Apple commands (`noko-apple-*`), capabilities requiring Apple frameworks (EventKit, UserNotifications, Phone/Audio) may invoke small macOS Swift helpers or Objective-C/CoreFoundation bridges on `#[cfg(target_os = "macos")]` with clean non-macOS stubs so Linux builds cleanly. Apple commands are standalone macOS CLI tools only and are **NOT** built-in `noko` workflow add-ons. |
| D17 | Rust + GPUI + Complete Lean 4 Specifications (owner, 2026-11-28) | `noko` implements the full `vemna`/`riela` scope in **Rust** (workspace crates) with a native **GPUI** desktop application (replacing Wails/WebView). Before Rust implementation begins, **all migration plans, implementation plans, and formal specifications in Lean 4** (`formal/NokoSpec/`) covering every domain from `vemna` and `riela` must be authored and adversarially reviewed via `riela` (`gemini-4-neon` + `gpt-6.2-sol`). Every Lean 4 module must compile cleanly under `lake build` with `-DwarningAsError=true` and zero `sorry`/`admit`. |
| D18 | Built-in Node Stall Watchdog & Escalating Recovery | Carried from `vemna` (`design-node-stall-recovery.md`): `noko`'s workflow runner includes a built-in periodic stall monitor with workflow-level default and per-node override `stall_threshold_seconds`, configurable recovery action (`nudge` e.g. `"continue"` or `rerun`), and escalation after `max_nudges` (default `2`) without progress to a fresh-session restart with a synthesized handover prompt. Formally specified and proved in `formal/NokoSpec/Core/NodeStallWatchdog.lean`. |

## Reference Repositories (Read-Only Sources)

- `/Users/taco/gits/tacogips/vemna` — Go port specifications, implementation plans (`impl-plans/`), design docs (`design-docs/`), and initial Lean 4 specs (`formal/VemnaSpec/`).
- `/Users/taco/gits/tacogips/riela` — Original Swift implementation (`Package.swift`, `Sources/`, `Tests/`).
- `/Users/taco/gits/tacogips/vemna/tmp/upstream` — Frozen upstream companion tool repositories (read-only).
