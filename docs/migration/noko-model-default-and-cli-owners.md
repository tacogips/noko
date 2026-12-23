# Shared Claude defaults and CLI ownership

First design against the combined candidate at `8560d038`. Implementation waits for explicit Neon approval. All verification remains open. Keep the Hako SQLite and odin-graphql pins, public APIs and unrelated modes unchanged.

## Evidence and scope

At Rust revision `a5e62e1a`, `src/commands/call_step.rs` delegates one selected step and `research.rs` sends questions to the bot host. Neither selects a new model from the command line. In the same directory `node.rs` handles action help before delegating run to `rrun`, and `plugin.rs` validates tails by action. Under `tests/integration`, `cli_research.rs` checks thread output and lifecycle, `cli_plugin.rs` checks owner restrictions and `cli_node_package_contract.rs` checks install rejection only. These tests leave native launch arguments and query dispatch to the Odin gates. Keep the existing single-step, research, node catalog, standalone execution and both plugin contracts. Do not import additional Rust commands.

## One model authority

For every accepted fixed Claude launch, the profile tuple stays `claude`, `.Claude_Code`, `claude-sonnet-5-6`, `.Medium`, with explicit model selection disabled. Only `modelswitch.CLAUDE_PROFILE_MODEL` spells the production default. Make `CALL_STEP_MODEL` and `research.MODEL_ID` compile-time aliases. The pure modelswitch package has no production imports. Reuse it directly and check the research dependency closure still excludes host, adapter, store and Miko code. Static strings need no allocation or cleanup.

Keep the existing effort representations in each consumer. The authorized flowrun grant sets `effort_medium` and research sets adapter effort to `.Medium`. Keep whole-plan admission, selected-step checks, grant validation, research identity and `.Deny_All` authorization before Miko dispatch. A model name grants no authority. Preserve all model matching, explicit-route constraints and unsupported-route refusals. No new flag, environment input, retry on another model or provider fallback.

## One contiguous group per family

For every argv preserve the first matching owner, spelling, borrowed slice, signal handling, output and exit status. Move the complete node run guard immediately after the catalog guard and the complete lifecycle guard immediately after plugin policy. Every crossed guard requires a different first word. Leave `rrun` in place. Retain separate explicit `args[1]` and `args[2]` comparisons with the existing length checks and direct `os.exit` calls.

| Exact words | Owner and arguments |
| --- | --- |
| `node list`, `node search` | `node_catalog_main(args[2], args[3:])` |
| `node run` | `nrhost.process_main(.Node_Run, args[3:])` |
| `rrun` | `nrhost.process_main(.Rrun, args[2:])` |
| `plugin config-dir`, `plugin config` | `plugincli.process_main(args[2:])` |
| `plugin list`, `plugin enable`, `plugin disable`, `plugin log` | `pluginlocal.process_main(args[2:])` |

Only the lifecycle branch in these groups calls `flowrun.native_ignore_sigpipe()` before dispatch. Exact words own malformed tails. Bare families, unknown actions and near matches continue to `aicli.process_main(args)` with full argv. Preserve root help and top-level search. Review the candidate diff for exactly two block moves and unchanged comparison inventory. Keep the existing catalog guard text and HEAD subsequence check.

## Acceptance

* In `verify:single-step` extend the offline call-step fixture to require exactly one model pair and one `--effort medium` pair on a successful selected agent launch. Keep independent literal expectations in the fixture, profile tuple tests and immutable `tests/research/check.py`, including its real startup check. Exercise a refused grant, unsupported route and attempted model override. Assert the specified status and diagnostic, unchanged receipts and catalog, and zero new starts. Retain `verify:research-threads` and `test:model-switch` for actual launch and policy coverage.
* Add real CLI cases under `tests/node_catalog/` to the existing `verify:node-catalog` mode loop alongside untouched `tests/nodecatalog/`. Check list and search JSON against synthetic IDs, run action help versus alias usage, missing ID and rejection of table output for run. Retain `verify:single-node-execution` for actual execution. Check near misses structurally without launching the agent fallback.
* Extend `tests/pluginregistry/` and `tests/plugin_owner_policy/` in `verify:local-plugin-lifecycle` and `verify:plugin-owner-policy`. Check list output, enable and disable state, log output, config-dir resolution and config readback. Reject missing operands and invalid policy requests with unchanged files. Pin status and both streams for each owner, including malformed requests that must never fall through.
* Reuse `CallStep.lean` theorem `issue_iff`. Issue requires and suffices for run rights, admission, live matching source, approved route, unique matching selection, reservation, zero prior use, positive slots, no cancellation and elapsed time below timeout. Replay `callstep.qnt` runs success, refusal, stale, reuse, cancel and expiry at seed 12345 through production Odin from decoded inputs. Compare every observable after init and each step. Require the clean refusal trace to pass and the missing_grant mutant on that trace to exit 1 with `STATE_MISMATCH`. Keep all existing proofs, models, mutants and guards. Native tests establish wire spelling and argv ownership outside the proof.
* Keep all seven tasks reachable from `mise run test`. Preserve assertions and counts except for genuine additions. Run checked and speed modes with bad memory fatal in native tests. Use pinned tools and only private synthetic fixtures under the checkout build root resolved before changing HOME. Keep generated traces and binaries under `.raven`. Verification owns scope and overlay checks and the seven tasks, with final exit status and complete log path required. The coordinator owns full integration.

Neon reviews hardcoding, readability, product behavior, proofs and test integrity, and reports remaining gaps separately. No approval or passing result is implied here.
