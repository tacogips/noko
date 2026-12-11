# Formal harness

The harness compares Rust behavior with the local Lean oracle. Oracle requests use named-object arguments; `Except` results use `{ "ok": ... }` or `{ "error": ... }`. The oracle may reject recursive requests with an oracle-recursion tag.

## Adapters

Each registry entry has one adapter. `Direct` compares results exactly. `Relational` supplies a named relation and an explanation for a deliberate difference in representation or domain. `KnownDivergence` additionally identifies a finding and limits the relation to inputs selected by `applies`. Adapter calls return `AdapterError::Decode`, `Domain`, or `Rust(class)` when decoding, the modeled domain, or a Rust operation fails; map these consistently to the oracle reply or `Except` shape.

A `ModelHelper` exemption identifies a runnable entry in the same module that exercises it. `ModelFixture` identifies data rather than runtime behavior; `CoveredByStorediff` names the operation that covers stateful behavior; `NeedsHook` names the crate, item and reason a hook is necessary; `NonRuntimePolicy` cites the policy; `Unshipped` names the decision and an absent workspace crate that marks shipment. The storediff catalog check is strict. `Pending` remains transitional for entries awaiting implementation. Known divergences and owner-ratified hook exemptions are tracked in `testdata/formal/divergences.json`.

Generators must constrain inputs to the adapter's documented domain and use boundary values alongside reproducible seeded cases. Relations must have descriptive names and explain their domain; they must not silently accept unrelated differences. The Google token-source pilot compares saturating machine arithmetic with Lean natural-number arithmetic for the supported expiry domain.

Name relations for their purpose and shape, for example `saturating_nat`. Numeric values modeled as Lean `Nat` and passed as strings must decode as `u64` for the pilot; out-of-domain values return `Decode` and match an oracle `{ "ok": false }` rejection. Do not accept string-number values outside the documented adapter domain.

Each `src/gen/<group>/<module>.rs` supplies `boundaries(function: &str) -> Vec<Value>`, `strategy(function: &str) -> Option<BoxedStrategy<Value>>`, and `exhaustive_domain_size(function: &str) -> Option<usize>`. A module also registers `GENERATOR` and provides `exhaustive_domain(function: &str) -> Option<Vec<Value>>`; when a finite size is declared, the explicit domain proves both membership and completeness of the stored inputs. Group dispatch already registers each module; adapter authors modify only their module file. The module generator is hashed in its vector sidecar.

Run `mise exec -- cargo run --locked --offline -q -p noko-formal-harness --bin noko-formal-vectors -- coverage` to print per-module counts.

## Regeneration and verification

Run `mise run formal:vectors -- --module Common.GoogleTokenSource` to build the oracle, regenerate that module and refresh the global input manifest. Pass `--all` to regenerate all modules. Commit vectors and their sidecars together with the global manifest. Run `mise exec -- cargo run --locked --offline -q -p noko-formal-harness --bin noko-formal-vectors -- verify-manifest` to check staleness without rebuilding Lean. The always-on suite replays committed vectors; the live tier is enabled by `NOKO_FORMAL_ORACLE=1`. `NOKO_FORMAL_CASES` sets the live case count (default 256). A live run prints its seed so a mismatch can be reproduced; it requires the built local oracle binary. Library callers supply configuration explicitly rather than reading the environment.

Live tests also accept `NOKO_FORMAL_ORACLE_BIN` (binary path), `NOKO_FORMAL_WORKERS` (pool size), `NOKO_FORMAL_TIMEOUT_MS` (request timeout), `NOKO_FORMAL_SEED` (32 hexadecimal digits), and `NOKO_FORMAL_MODULES` (comma-separated module filter). The module filter also limits committed-vector replay in the always-on tier; when unset, all runnable modules are replayed. These settings are parsed by the test caller and passed into the library.

## Plugin Lean coverage (P9-PLUGLEAN)

Every plugin slice follows these rules:

- Lean definitions are total. Recursion uses only `Oracle.Fuel` with the `-- oracle-recursion: <kind>; bound; proof` tag and a named theorem. Do not use `sorry`, `admit`, user axioms, `unsafe`, or `partial`.
- State safety and privacy properties as theorems, not only examples.
- Every definition is an oracle entry with at least one Lean example, or is excluded in `formal/Oracle/Exclusions.lean` with a category and reason.
- Codecs use explicit combinator instances and the uniform `{ok}` / `{error}` `Except` encoding.
- Every adapter is Direct, Relational (with a named relation and explanation), KnownDivergence (with a new P9-DIV-<ID>, never masked, reported in summary.md), or a justified exemption.
- Generators include boundary and hostile inputs and a seeded fill, with at least 200 vectors per runnable entry unless an exhaustive domain is declared.
- Keep every Rust source file below 1000 lines.
- Product changes are limited to the P9-O3-HOOKS pattern: add `[features] formal-hooks = []` to the crate manifest, then add `#[cfg(feature = "formal-hooks")] #[doc(hidden)] pub mod formal_hooks;` in lib.rs. The separate src/formal_hooks.rs contains only thin re-exports or wrappers, no new logic, behavior change, or unsafe code. Only the harness dependency enables the feature.
- Prefer public APIs and tempdir-relational adapters over hooks.
- After every Lean edit, run `mise run formal:vectors`; update the registry when oracle registrations change.
- Flip the slice's ledger rows to modeled when complete.

The plugin crate ledger is a strict gate in every mode: rows must be sorted by path and cover the scanned plugin crates exactly. Class B rows must be modeled with a runnable registry entry, resolving Rust function references, and a direct harness dependency. Class C rows must be exempt with a category and substantive reason. Unknown fields, unknown statuses, and todo rows fail. A plugin NeedsHook exemption fails unless its exact entry has an owner-ratified decision in `ratified_needs_hook`; unresolved hooks are recorded for owner disposition.

## Residual obligations (D-P11-FORMAL-ACCEPT)

- The `effectiveExecConfig` replay checks autoInstall offline gating and the project-cannot-disable-sandbox theorem against adapter logic, not production. Establish production correspondence; the offline gate is `auto_install` in `src/commands/plugin/config.rs`.
- Lean `resolveEffectiveMaxSlots` accepts zero slot inputs, while the Rust adapter rejects zero. The generator restricts replay to positive slot counts; zero remains outside the compared domain.
