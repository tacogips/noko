# Public catalog account test selection

## Decision

On Darwin the only task change is the webcli command inside the existing
`verify:graphql-public-catalog` mode loop in `mise.toml`. Land it together
with the two dependent pin substitutions below in one implementation commit.

```sh
counted odin/webcli "$work/public-webcli-$mode.log" $linked -define:WEB_ACCOUNT_CLI_TESTS=true -out:"$work/public-webcli-$mode"
```

The boolean defaults to false and guards only three registrations in
`odin/webcli/account_darwin_test.odin`. Keep the default, source, shared flags,
other commands and task dependencies intact. Keep one unfiltered run per mode
with vet, fatal bad memory, one test thread and both Raven attributes.
No name filter, second run contributing to the count, or global define.

The invariant is exact name equality. Retain all 30 original webcli tests
once each, including the 25 in `tests/web_actions/check.py`'s webcli list,
the four quota names in `tests/native_completion/services/odin-tests.txt`
and `webcli.ordinary_host_document_contains_packed_bytes_and_exact_csp_tokens`.
Add exactly the three names pinned by `tests/browser_account/launch.json`.

- `webcli.account_cli_parser_preserves_launch_arguments`
- `webcli.account_cli_entry_accepts_standalone_help`
- `webcli.account_cli_entry_refuses_invalid_and_mixed_modes`

All three are `proc(t: ^testing.T)`. The runner owns the handle.
Private `parse_account :: proc(tail: []string) -> (Account_Options, lw.Account_Result)`
borrows argv for the synchronous call, including the returned root, origin
and raw_port strings. The parsed port is `u16`. The tests check `.parsed`
and 65535, then `process_main :: proc(tail: []string) -> int` for help
(0) and invalid or mixed forms (2). No new API, imports, resource ownership,
host launch or account root. The browser manifest specifies a null root
for webcli. Preserve its separate exact selections (6, 7, 4, 3, 4), flags
and no-skip checks in `gate.py`.

## Closed context for the standalone change

The reviewed source parent is `331fae5f912fc5352afdc1ed49b2dc306222864d`.
The supplied parent observation is `closed_context(manifest) is True`.
A design-only descendant must still have these exact inputs. Record the
actual implementation parent and compare all three files before editing.
These are SHA-256 values over raw bytes, except for the parsed config row.
The right column gives independently derived expectations for this one
change, with no other repairs included.

| Input | Parent | Expected |
| --- | --- | --- |
| `mise.toml` | `5a7a2b131031856e0d904a829fde58a3122b5803e8e395062498e776a532371a` | `dbec60a31adcd35f86f8d74d9af16a24c97925b7a622e37a4e97e5c8748beed3` |
| Parsed config key (`miseBaseline`) | `ce80b828114d13dedd22055919a8c4ed93e12434f540257c5b00d4f99dc075be` | `877d39fd35f68956a917c898b1ba06930d26371efcb293cff77a6d68d501a41e` |
| `tests/browser_account/launch.json` (`MANIFEST_SHA256`) | `46572aca01075c6f9d96d48b6281a822c4589fa5228c775ea86afb3dd55cd014` | `9e784a0e65506e6e14b9519bfb291db9fad7422263acb7683d2c1c51d625d657` |
| `tests/browser_account/gate.py` | `fc72d7e1738ae0fd9f08ea661eb5a37d107c17b0042ac8be2f940a5364932579` | `4cf3d8a19a1d591dfc58410612543527811a9a5bce52b48d2131bb00d76545dc` |

Derive expectations from the frozen parent before looking at candidate
digests. Stop on any mismatch or ambiguous substitution. Never refresh a
pin from the working tree or a failure message.

1. Parse the entire parent TOML with `tomllib`. Require the
   `verify:browser-launch` task to equal the parent manifest's `miseTask`
   and exactly one occurrence in `tasks.test.depends`. Remove only that
   task and that occurrence from a copy, preserving all other data and
   list order. For both parsed keys use SHA-256 of
   `json.dumps(config, sort_keys=True, separators=(",", ":")).encode()`
   with Python defaults. Require the parent key above.
2. In that copy change only `tasks["verify:graphql-public-catalog"]["run"]`.
   Match the following whole line exactly once, including two leading spaces,
   and insert `-define:WEB_ACCOUNT_CLI_TESTS=true ` immediately before
   `-out:` (one trailing space). Compute the expected parsed key above.

   ```sh
     counted odin/webcli "$work/public-webcli-$mode.log" $linked -out:"$work/public-webcli-$mode"
   ```

3. Replace only the parent `miseBaseline` hex string in the original
   manifest bytes with that expected key. Hash the resulting bytes including
   the final newline, without JSON reserialization. Replace only the
   `MANIFEST_SHA256` string literal in the parent driver with that raw
   manifest digest. Preserve every other byte, including all gate logic.
4. Independently compare the candidate's parsed config after the same
   wiring checks and removals to the entire expected object. Also require
   byte equality to all three parent files with just the specified edits,
   the expected hashes, and no other implementation diff or mode changes.
   This catches even formatting changes and dependency moves hidden by
   normalization. Keep a single exact pin at each layer and no new exclusions.

### Coordinator controls

Use isolated copies for each negative case. Exercise the real
`load_manifest` and `closed_context` paths as applicable, without changing
pins to accommodate mutations. Require rejection for the stated reason.

- With the original driver and manifest, the task edit alone must fail
  `baseline task definitions`. With the amended manifest and original
  driver, require `pinned launch manifest`. With both new pins but the
  original TOML, require `baseline task definitions`.
- Starting from the complete candidate, alter an unrelated task's parsed
  run string alone. Require `baseline task definitions`.
- Change the browser task command alone (`mandatory A task`), remove or
  duplicate its test dependency alone (`test dependency multiplicity`),
  then separately remove only the task (`dangling test dependency`).
  Removing both returns false and must fail the explicit True requirement.
- On the clean implementation commit require manifest loading and
  `closed_context(manifest) is True` before and after the full
  `verify:browser-launch` run. Require zero exit, `mandatoryTask` true,
  unchanged wiring and all existing checks and evidence. Equality of two
  false wiring results would be insufficient.

### Later cumulative integration

This proposal covers only the single insertion above. For a combined
change, separately review a plan listing the common frozen parent and
its pins, each approved task edit with exact before and after text and
application order, and the expected combined values for every table row.
Compose those edits on the parent in memory, resolve overlaps by fresh
review, then derive one final parsed key and one raw manifest digest.
Require the exact combined diff, atomic pins, all constituent controls
(including rejection when any required edit is omitted), and fresh
coordinator acceptance on the combined commit. A changed parent requires
new derivation and approval. No external delta is authorized here.

## Counting and independent findings

`tests/catalog_admission/counted.sh` owns the subshell and redirects one
`odin test` to the complete log. A failed process fails immediately.
`test_count.py PACKAGE_DIR LOG_FILE` scans direct `*_test.odin` files,
excluding build-ignore files and stripping full-line comments. It matches
indented declarations even under disabled guards. Keep nonempty, unique
names, every REQUIRED check for catalog, planhost and flowapi, exactly one
Finished match equal to the declaration count and the success message.
Counts below are source observations, never replacement expectations.

The first six calls have 12 workview, 5 publiccatalog, 8 cataloggraphql,
7 store, 2 consumer and 5 webdispatch declarations. No analogous disabled
registration found there. Two separate repairs need review outside this change.

- **webhost precedes webcli.** Four of 34 are behind
  `WEB_ACCOUNT_HOST_TESTS`. Expect 30 by default and an early stop.
  Follow the browser gate's webhost row in that call alone, enabling
  `-define:WEB_ACCOUNT_HOST_TESTS=true` and supplying
  `-define:WEB_ACCOUNT_HOST_TEST_ROOT=<canonical-private-directory>`.
  Own a fresh 0700 directory per mode under task scratch, clean it on exit
  and retain serial execution for process signal handlers. Require all 34.
- **main follows webcli.** Of 739 declarations, 38 require
  `NOKO_INBOXPROOF` and three require `NOKO_INSTAGRAM_TLS_TEST`, predicting
  698 registrations with the wrapper's existing key, barrier and media setup.
  This also affects the counted main calls in catalog-admission, workflow-activation,
  workflow-consolidation, catalog-lifecycle and graphql-catalog-roots.
  Design an isolated fixture owner for one unfiltered run with both defines
  true. Supply verified ITF, history and prefixes plus compatible local relay
  peers from `tests/inboxproof/check.py` and its inventory, and private TLS
  PEM, port and audit from `odin/connectors/instagram/tests/offline.py`.
  Prove peer routing and fixture isolation across test order, reap peers
  and retain all dedicated selections and controls. Defines alone cannot
  supply these inputs. Keep the unrelated EES reply process fixture off
  (outside the scanned suffix). The desk test already registers unconditionally.

Other gates keep their own contracts. Public console's column-zero scanner
sees 30 default webcli tests. Web actions compares column-zero names exactly
against its 25, so the four quota tests and packed document already appear
unlisted there. Track that separately without changing its selector or
oracle. Neither scanner defines catalog coverage.

## Acceptance owned by the coordinator

The supplied comparator reports 30 finished against 33 declared, then success
with exactly the three additions. This is focused evidence only. On the
implementation commit compare the original and amended invocations in private
Darwin scratch. Require the original count rejection, unchanged original name
set plus precisely the manifest delta in passing runner states, and the real
amended wrapper exiting zero with 33 finished and success. Use separate
diagnostic state logs if needed for identity. Never splice summaries.
Keep complete log paths, argv, commit and final exits for each result,
including the closed-context controls. Incomplete evidence leaves the
corresponding gate open.

Use `scripts/check-modes.sh` (none, plus speed only for
`ODIN_CHECK_RELEASE=1`). Keep the whole task open until all nine calls,
CLI builds, dependency checks, Lean proof, Quint witnesses and invariant,
seeded production replay, mutants and loopback suite succeed unchanged.
The coordinator retains `verify:check-modes`, `verify:safety` and final
`mise run test`, including the mandatory browser gate. This command
selection introduces no state machine or exact algorithm and needs no new
formal obligation. No execution or verification was performed for this design.
