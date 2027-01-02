# CLI and storage ownership

The 712-path candidate on `8560d038` has two joins. The three indexed patches add a missing intake route in `main.odin` and competing reservations in `service_serve.odin`. Preserve the automatic merges and compare each delta with `git show HEAD:PATH`.

## Dispatch invariant

Select one owner from borrowed argv before signals, input, environment access, files, binding or launch. Exit with its result. Keep exact root `-h` and `--help` first and the agent fallback last.

Within the single `args[1] == "hook"` branch, apply these rules in order.

| Tail | Owner and observable result |
| --- | --- |
| First token exactly `intake` | Call `hook_main(args[2:])` once, retaining the verb. Sole leaf help alias prints the operator block and exits 0. Invalid flags exit 2 with usage and the block. Only successful `hk_parse` reaches registration, then loopback intake. Bad registration exits 1 before bind. |
| Exactly `-h` or `--help` | Call `hook_main(args[2:])` once. Its existing `hk_help(false)` prints the family heading and block, exit 0. |
| All remaining tails | Call `hookcli.process_main(args[2:])` once. Preserve missing vendor, unknown vendor and invalid argument diagnostics with exit 2. Keep vendor stdin, file, dry run, skipped results, redacted receipts and failure exits. A later `intake` can be a filename. |

Use one call site per host. Remove unreachable empty and unknown-command branches from `hook_main`. Keep the intake usage renderer and its output failure handling. Never retry a rejected tail with the other parser.

## Receipt diagnostics

In `tests/hook_intake/process/check.py`, edit only `usage_and_help` before `# Range ends`. Move exactly these two inputs from the generic usage loop to explicit process assertions. Each must exit 2 with empty stdout, create no store and match the entire contiguous stderr byte literal.

| Input | Exact stderr |
| --- | --- |
| `hook` | `b"hook error: expected hook vendor claude, codex, cursor or gemini\n"` |
| `hook bogus` | `b"hook error: unknown hook vendor\n"` |

Keep bare `hook intake`, incomplete `--once` and every malformed flag and value in the original loop with exit 2, empty stdout and the `b"noko: error: usage\n"` prefix. Keep the no-creation check after both groups. Preserve range endpoints, help, registration and all agent hook tests unchanged.

## Other routes

Retain one each of routine, search-index, events, storage and worker. Preserve scoped node, plugin, loop and workflow selectors, mixed-mode refusals and stored-run precedence. Keep TUI input and reconnect behavior. Storage help and misuse start no child. Valid requests retain the pinned Soko sibling protocol, grant checks, cleanup and unknown mutation handling.

## Reservation invariant

Keep one sorted, deduplicated static `SERVICE_RESERVED` in the host. Take the union of top-level word comparisons in main, every non-option command in public `operator.at` syntax alternatives and all prior reservations including `quota`. Include both `routine` and `worker`. Stay within `sm.MAX_LIST`. Pass the borrowed slice unchanged to `sm.open_service`. A workflow collision yields `.Duplicate` and host code `source`. A reserved command or action name or alias yields `.Compile` with `.Reserved_Alias` and code `compile`. Both refuse with exit 1 before reading the bearer or binding. Malformed serve argv exits 2 before I/O.

## Acceptance

* Add a `#+test` regression in `odin/cmd/noko/registration_join_test.odin`. Share its assertions with `service_reserved_covers_every_shipped_top_level_command` so both existing filters exercise them. Derive words from production `args[1]` comparisons including grouped and guarded selectors. Exclude options, comments and subcommands. Compare the union of those words, registry words and legacy reservations against the actual array without a copied list or fixed count. Retain duplicate checks. Exercise real manifest refusals and an unreserved success control. Run the new test explicitly, all eight named service tests and the two-test worker selection.
* Extend `odin/operator/tests/check.py` against both binaries. Compare bytes, status and unchanged scratch state for root, family, leaf, storage and TUI help, malformed tails, near misses and vendor previews. Retain all 139 ordered operators, real intake and receipt fixtures, terminal control and input gates. Check for merge markers, duplicate declarations and shadowed selectors.
* Verification owns the 61 preflights and 56 targets. Preserve public package boundaries, Hako, Miko, odin-graphql and Soko pins, native SQLite and storage doctor checks, isolated Gmail fixture dependencies and negative controls. Keep Lean proofs, Quint coverage, production replay, independent failure controls and fatal memory checks in both build modes. Use isolated offline fixtures only. Record each final status and complete log path. Incomplete logs cannot establish a pass.
* Neon reviews the whole candidate independently for correctness, omissions, magic numbers and readability.
