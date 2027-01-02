# Slice A graph review on the original integration

Keep [the launch gate](browser-launch-gate.md) and [CLI selection](cli-test-selection.md)
in force together. This is source inspection only. No gate has run here.
The invariant is exact agreement among independently reviewed paths and
edges, source selection and compiler inputs for each build on each target.
No refresh from discovery, partial acceptance or promotion.

## Separate the two comparisons

1. Freeze the original v1 lock at `b3a41081556cb72e0e0ce1b00e2d5e1e68c36df1`
   (P), raw SHA-256 `905fa902b1e14d0f94ce351446cccdc6ccba1f23c9037203d83a5dc505dc8d2c`.
   **Before tags**, compare lock to actual P. Retain the two reported
   exit-1 diagnostics (ivdeps92a and ivtags93p) as failed parent evidence.
   Neither establishes a browser verdict. For example the CLI directory
   output omits locked vendor/hako/search and vendor/soko/odin/sigv4.
   deps.py resolves paths and prints only checkout directories. Investigate
   checkout custody and full exports before inferring any deletion.
   Packaging image bytes changed since 13e912469 while the direct import
   remains core:strings. Rebind bytes even for unchanged edges.
2. Use complete canonical trees with pinned populated dependencies, prepared
   Hako SQLite and HTTP TLS, matched toolchain, SDK, flags and collections.
   Inventory every pre-existing addition, loss and changed field per graph
   with source site, introducing revision, reachability and owner. Preserve
   early failures including inventory and task failures. Missing sparse
   files, links, unresolved imports, tool or compiler disagreement cannot
   justify a pin edit. Require separate independent review and a separate
   prerequisite commit for any necessary baseline correction. Re-establish
   exact pre-tag agreement and retain the P comparison. Stop on unresolved
   drift, even if a later removal would hide it.
3. Compare that reconciled parent to one complete candidate. Freeze expected
   paths **before** inspecting candidate output from the parent lock, approved
   baseline delta and literal A–I inventory cross-checked against P blobs
   and ivtestpaths92. Keep separate signed-off diffs even when paths overlap.
   Preserve the old-lock rejection on the tagged tree at the intended CLI
   comparison. An earlier unrelated failure cannot witness that control.

## Exact comparison procedure

For each Darwin target `amd64`, `arm64` require all seven IDs in each map.
Test builds are odin/{localweb,webauth/local,webhost,webcli} and
tests/browser_account/replay with `:test` appended to each ID. Ordinary
builds are that replay and odin/cmd/noko. Use each builds entry and Boolean
test flag verbatim. There is no locked CLI test ID.

* In each tree use its own gate module and ROOT. `load_manifest()` checks
  the raw pin. Require sorted unique path arrays and exact odinEdges key
  union across all 14 arrays separately, before conversion to maps.
  Compare `odin_graph(root: Path, entry: str, target: str, test: bool) -> dict[str, Edge]`
  against `{p: m["odinEdges"][p] for p in m["buildGraphs"][target][id]}`.
  Edge has package str and imports, loads, links each list[str]. Record both
  path differences and every common-path field difference even after the
  first mismatch. Trace `selected_file(path, text, target, test)` and
  `odin_edges(text)` through imported packages. Audit actual directives,
  aliases, repeated sites, guards and bodies separately since edges deduplicate.
  `check_graphs(m, target)` asserts against module ROOT and fails fast.
  A normal invocation checks only the host architecture.
* Independently retain each real build's `-export-dependencies:json` and
  `-export-dependencies-file:REPORT` with the gate's native/test recipes.
  Use `build_inputs(root, graph, odin_root)` for paths and system links,
  `dependency_report(report, checkout, odin_root, graph, entry_remap)`
  with the reviewed map and only the gate's mutant copy-to-original remap
  (otherwise empty). Require exact checkout source_files including vendor,
  review load_files against literal sites and mandatory packed load, bind
  library bytes, archives and SDK stubs. Reject duplicates, aliases,
  escapes and unexplained deltas. Keep raw reports and before/after hashes.
  The strict CLI object query and separate CLI test exports remain additional.

## Smallest authorized proposal

Follow 02eadbe7c and 13e912469. The 37 A–E paths and I occur only in the
two locked CLI arrays. Remove exactly those 38 per target and their now
unreferenced edge rows. F–H contribute zero. Expect all twelve other arrays
unchanged. Retain shared edges including Resend cli_test and X contract_test
under their spec directories in webhost and webcli tests. Prove surviving
import routes, including registry, voice and runhost. Any further loss needs
an independent last-import explanation and separate approval before editing.
No blanket suffix filtering, vendor pruning or graph expansion.

Require separate worker approval first. In main move only the unchanged
Darwin cuts-guarded `Ees_Reply_Test_Transport` (roots, one grant, setup),
`ees_reply_test_transport_open :: proc(f: ^Ees_Reply_Test_Transport) -> bool`
and `ees_reply_test_transport_close :: proc(f: ^Ees_Reply_Test_Transport)`
from I into events_reply_worker_darwin.odin. Its sole edge change adds
core:crypto/cert_store, core:os and core:strconv to imports. Keep vet uses
inert, cuts default false, nil setup off, credential checks and synchronous
private CA/loopback borrowing on, client closed before roots. Keep reader,
callbacks and process test in tagged I. Require 47 exact prefixes plus
that split and I prefix. No other source changes.

After independent source and lock review, commit the complete selection
and dependent lock atomically on this line. Browser scope is only those
buildGraphs and odinEdges edits in tests/browser_account/launch.json and
the matching MANIFEST_SHA256 literal in gate.py. Independently hash final
raw bytes including newline. Reject unrelated reserialization or any other
field, source pin, instruction, validator, task or control change.

## Acceptance remains open

* Preserve all 189 declarations, source anchors, ordered Inbox inventories,
  exact diagnostic sites and mutant first failures. Check prefix line shifts
  and staged patch uniqueness. Exercise ordinary and test cuts off/on,
  tests/event_reply_worker/check.py with its separate CLI and selected
  main.events_reply_process_fixture, all refusals and six crash cuts.
  Audit staged worker copies for missing or duplicate imports. Services
  export follows nonsuffix I despite its tag. Keep snapshot digests under
  separate review, productivity's injected fixture and Deskproof staging
  independent. Block on missing prerequisites or roster/count conflicts.
* Coordinator retains every CLI selection, importer, package, safety and
  final integration gate. Require verify:browser-launch on both Darwin
  architectures, none and release-added speed per check_modes. Preserve
  all other manifest fields verbatim, eight gate and six replay controls,
  6/7/4/3/4 native tests, AccountPort audit, exhaustive safe, 37 nominal,
  five disabled, 1,000 simulations, ten refutations, 1,047 traces, every
  operand, observation, witness and ten compiled first cuts. Keep installed
  identity and all six launch groups, numeric-only document and health,
  zero protected dispatch or session creation, busy refusal, absorbing
  authority loss and ordered cleanup. No new state machine or exact
  algorithm arises here.
* Keep formal, current correspondence and production verdicts separate.
  Bind exact reviewed commit, pins, inputs, modes, binaries, terminal exits,
  complete persistent log paths, hashes and cleanup including failures.
  Apply existing freshness rules. Missing evidence or independent review
  leaves acceptance open.
