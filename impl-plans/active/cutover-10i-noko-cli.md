# CUTOVER-10I: Root `noko` CLI and Composition JSON

**Status**: Ready
**Plan ID**: IMPL-10I
**Design Reference**: design-docs/specs/design-verification-cutover.md, section 5.2.1
**Depends on**: none
**Created**: 2026-12-11

## Intent and context

Documented CLI JSON is wire output. `tests/cli_search.rs` `search_json_schema_stable`
fails feature-on because hit objects keep insertion order.

**Non-goals**: no output-shape, flag or exit-code change; no edit to tests that
already pass.

## Tasks

### TASK-1: Established defect

`src/commands/search.rs:266`: sort the printed value. `jsonl` and any sibling
branch printing the same hits get the same treatment.

### TASK-2: Request and control-channel bodies

Classify and fix: `src/composition/instances/remote.rs:126`,
`src/composition/instances/client.rs:81`, `src/composition/serve/tui_http.rs:63`,
`src/composition/serve/control.rs:130`, `src/composition/serve/lifecycle.rs:334`,
`src/composition/hook.rs:50`, `src/composition/mesh.rs:475` (984 lines: no net
growth beyond 999), `src/composition/drones.rs:88`,
`src/composition/drones/readonly.rs:66`, `src/composition/drones/worker.rs:81`,
`src/composition/drones/turn.rs:96,122,234`, `src/composition/drones/launch.rs:247,547`,
`src/composition/execution/standalone_policy.rs:196`,
`src/composition/instances/store.rs:155`, `src/commands/tui/remote.rs:37`,
`src/commands/run/remote.rs:109`, `src/commands/work/specialist.rs:287`,
`src/commands/work/specialist/serve.rs:95,325-358`,
`src/commands/work/package/local.rs:432`, `src/commands/workflow/definition.rs:314`,
`src/commands/workflow/validate.rs:134`, `src/commands/workflow/copy.rs:161`,
`src/commands/services/events/operations.rs:287`, `src/commands/voice/helper.rs:105`.

Database payloads only re-parsed by Noko are Out. Drone definition bytes
(`drones*.rs`) are Integrity if any of them is hashed or compared.

### TASK-3: Printed CLI JSON

Classify and fix every `println!` of a `json!` value or of `to_string(&value)`.
A `json!({"key": rows})` wrapper is order-sensitive whenever `rows` came from
`json!` or `to_value`, because the whole value is then sorted feature-off.

Files: `src/commands/{catalog,send,knowledge,drone,node,security,mesh,topic,plugin,voice}.rs`;
`src/commands/maintenance/{cache,memory,storage_container}.rs`;
`src/commands/run/{execute,silence}.rs`;
`src/commands/services/{events,instance}.rs`, `src/commands/services/routine/schema.rs`,
`src/commands/services/graphql/schema.rs`;
`src/commands/session/{baseline,inspect,loops}.rs`;
`src/commands/work/{package,task}.rs`, `src/commands/work/package/{local,publish}.rs`,
`src/commands/work/task/local.rs`;
`src/commands/workflow/{consolidate,inspect,lifecycle,list,register,validate,versions,definition}.rs`.

Pitfalls:

- `json!(typed_struct)` and `json!({"k": typed})` go through `to_value`, so they
  are sorted feature-off and **need** the sort. `to_string(&typed_struct)` emits
  declaration order in both modes and must **not** be changed to `to_value`.
- One small private helper in `src/commands/mod.rs` (or wherever the shared
  command helpers live; check first) beats fifty inline sorts, if that file is in
  `writePaths`. If it is not, sort inline.
- GraphQL responses printed by `services/graphql` keep field-selection order; a
  client may rely on it. Check that the type is `async_graphql` and, if so, leave
  it (Out).
- Keep pretty versus compact formatting as it is.

## Test cases

| Situation | Expected |
|---|---|
| `cli_search` `search_json_schema_stable` | Passes in both lanes, unchanged |
| CLI tests of each edited command that assert JSON text | Pass in both lanes, unchanged |
| Fixed Integrity site without coverage | One fixed-bytes assertion beside it |

## Verification

Both lanes: `-p noko`, `binary(cli_search) & test(search_json_schema_stable)`, then
the `cli_*` binaries of edited commands that assert JSON text. Clippy: `-p noko`.

## Shared Contract (binding, read first)

Follow `impl-plans/active/cutover-10-shared-contract.md`: the JSON rule, worker
rules, lane commands and invariants. In short: sort explicitly, never edit
goldens or loosen a check, edit only this plan's `writePaths`, no git writes, no
`cargo fmt`, both lanes must pass, evidence under `target/CUTOVER-FIX/impl/IMPL-10I/`.

## Progress Log

The worker appends: one row per candidate (`file:line | Integrity, Wire or Out |
reason | action`), file hashes, commands with exit status and log path, and
amendment requests.

| Session | Work done | Evidence |
|---|---|---|
| 2026-12-11 | Plan created | - |

## Done criteria

- [ ] `search_json_schema_stable` passes in both lanes
- [ ] Every file above has a classification row (one row may cover a file's sites)
- [ ] Every Integrity or Wire candidate is fixed
- [ ] No touched file reaches 1,000 lines
- [ ] Clippy clean
