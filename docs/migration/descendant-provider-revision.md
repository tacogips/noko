# D55 · Integrated GraphQL dependency for descendant progress

This addendum replaces only the conditional E adoption calculation in
[the approved wire policy](descendant-wire-policy.md). All its obligations
remain, including independent review of the combined inputs. D55 and Q1
stay open. This design changes no dependency or acceptance authority.

## Frozen inputs

Use the complete Noko tree N = `02ab187f7d0a10cff68c632db46c3a3fb254242e`,
tree `a963201ab30ae2aab8c4003718c26f9f5a418a9e`. Relative to policy P
(`a2e7add7cf39d3640551bda44af5898693a3db72`) the entire difference is
five regular 100644 paths. These are the resulting blobs.

| Path | N blob |
| --- | --- |
| + docs/migration/descendant-wire-policy.md | d0795d40de4a963a4ad5e9897794ba8f876a04a2 |
| docs/migration/native-integration-observations.md | 99d297df114564924015547e81c17b7ba75ebaf2 |
| odin/publicsessions/publicsessions_test.odin | 6cb672aa366d599df5b19eeecf1fa02ead2841a5 |
| + odin/runhost/session_views_darwin_test.odin | fc1ee831565e7e12e4a5b9bab1dae17ba9e51248 |
| tests/graphql_public_sessions/check.py | f3feb4e1109ce12cf3d7cfb356621aba3f3b5dd2 |

Retain the already composed pure and confirmed vectors and both literal
inventory additions. The observations at N describe their joint evidence
at c6f23b15f. Do not reapply them or credit them as mounted results.

| Provider reference | Exact commit |
| --- | --- |
| O, N's current gitlink | fe4816fa63e14c8694a26276130b96fc21085118 |
| B, reviewed main base | b479c6cd0b411a964063f274badb62cc3084c4ad |
| E, implementation comparison only | eb599c4b4390a2d21c8733b967e217ebfc6f5721 |
| F, sole adoption target | 5d798bf55b7e1a75a92e1d21e7cb6690c3e83d3f |

F is the published integration revision on
`integration/bounded-query-result-20270101`. Never resolve a moving tip
as the input. Publication does not establish a merge to main.

## Provider trees and overlapping deltas

The supplied `.riela/incoming/gchain120b.log` records the following
provider trees. Its `gchain120-trees.json` manifest has SHA-256
`60ba2925c90cb26a587968e89324ab39e0c59a8d5bc68541af2812f54cfbb541`.
The last column tracks the sole overlap, `graphql/implementation.md`
(mode 100644 throughout).

| Revision | Tree | Paths | Document blob |
| --- | --- | ---: | --- |
| O | `2aa5e3522f851565750365e0e80df27432345e8c` | 81 | `e3fffb2c088f4b5626aaa7617df30e56cd7f85aa` |
| B | `77da3d11ef35f5eea8e562086ddf8122576ae9ea` | 83 | `3ee33c6f9f0f700ffa84ec08eeaac08266920756` |
| E | `5af2ff11f892526b5c12bfece335acbacd91e4c0` | 84 | `5849bf9c06dc87540f33630f02bdfd7d6320f75e` |
| F | `934506980132c7666b8f58d88a66af352e7a1d99` | 89 | `5849bf9c06dc87540f33630f02bdfd7d6320f75e` |

The three supplied diffs show 34 paths on O→B (two additions),
five on B→E (one addition) and five on E→F (all additions).
B→F therefore changes ten paths, six added. Only the document above
changes on both O→B and B→F. Its final blob differs from O, so O→F
contains 34 + 10 − 1 = 43 distinct paths, including eight additions.

The supplied full-index O→F provider-delta.diff has SHA-256
`bda5cbfc22f92aca5bff074d3aebabf2094d1eb7f55bac0dde4dcc23984cd589`.
The B→F provider-from-main.stat has SHA-256
`8ee4f93ff9433cb02ed78794578491d92d5a118832329f31404ba62390ffeebc`.
The independent review-provider-combined-boundaries.json covers O, B
and F and approves F with no P0/P1 findings. Its SHA-256 is
`6587ba5153f524f6f27ad4f6af4fc6354e53bd4c4bde244739e621b4ee53fc05`.

**O→B (`gchain120-old-base.diff`).** The nested 160000 input at
`vendor/odin-graphql/vendor/raven` changes from
`fbc2ff1d6ed7b239a770a9d003f6f9ade0c85839` to
`9fb5bc05a5e8e5299daec843e15e59b1f72c0258`. B→F retains that pin.
The provider's .gitmodules still maps vendor/raven to the Raven repository.
Noko's separate vendor/raven already has the latter ID throughout.
The nested change travels inside F. No eleventh Noko gitlink or change
to the top-level Raven bootstrap, input list or authority follows.

The other 33 paths in this leg are the seven skill/helper files,
.gitignore, five graphql-server prompts, AGENTS.md, README.md, the
ravendone migration document, mise.toml, raven.json and these graphql
inputs. The migration document and raven.json are the two additions.
The five O→B graphql documents are design.md, implementation.md,
json-object.md, list-origin.md and tests.md. In implementation.md only
the F8 note changes, generalizing the coordinator's formal verification
assignment. The ten remaining files are proofs/Budget.lean
(binding comment), specs/{admission,http_dispatch,json_object,list_origin}.qnt
(named inputs and witnesses), replay/{http_dispatch,single}/main.odin
(multiple traces and the object fixture), verify.py and verify_lean/
{budget_lean.gen.odin,main.odin} (including private foreign declarations
with preserved ABI). Preserve the migrated runner, altered-trace controls,
generated bindings and differential oracle. No engine, internal, transport,
example or external test source changes in this leg.

**B→E (`gchain120-base-impl.diff`).** Under graphql, coerce.odin,
execute.odin and mount.odin change in place. implementation.md documents
the result-depth API and retains B's F8 edit. root-result-depth.md is added.

**E→F (`gchain120-impl-final.diff`).** The only changes are additions
under graphql/tests, namely bounded_response_adapter_test.odin,
bounded_response_ownership_test.odin, result_depth_admission_test.odin,
result_depth_output_test.odin and result_depth_test.odin. The B→F stat totals
1,905 insertions and 16 deletions. Preserve the final repaired fixtures,
including the typed body and Darwin reader. No prior test, transport,
verification input or nested pin changes from B to F.

| Runtime file | O and B blob | E and F blob |
| --- | --- | --- |
| coerce.odin | d9c98d86349d5c8dc28634e52f61f18c179cf7fd | 2b405578dacf39c8f9ea0527d3664173bfe67ee4 |
| execute.odin | 8f5c5c60f43fcde562155b0d47bc05723178689c | 323c45e17c8659fb22026dc0de60a7b56c2f2071 |
| mount.odin | 86ad7496d9fdd2bbd2a8b19fe2ee485163be24e1 | fe13602d0cfca8cca406991ab560aa4294674fea |

## Atomic Noko projection

Start from N's raw Git blobs, identical to P here. Change only the
160000 vendor/odin-graphql O→F and these two 100644 files in
tests/browser_account. On launch.json line 18 at zero-based byte 540,
replace the unique 40 ASCII hex digits of O with F. Hash the entire result.
On gate.py line 23 at byte 461 replace the unique 64 lowercase hex
digits of MANIFEST_SHA256 with that new manifest digest. Both new strings
were absent in their preimages. Both inverse substitutions recover the
original bytes. Include final LF, preserve lengths and all other bytes.

| File | Bytes | N SHA-256 | With F SHA-256 |
| --- | ---: | --- | --- |
| launch.json | 1268125 | 362217d591cd4e373f8b457a2819c143e56a0280db6640349966507181b11680 | a5afc127410e09fcb09a444b89b607820682c32788d73457ed1bead4247faca2 |
| gate.py | 57909 | 6f7bc832c5f8249bcf15ece0b589f2265d8a6c5f81909ac8d4e2e4c228f3da12 | aa17cfe131d65417f4ca40fd161f1ad57892b8161f64b3f2b48b1d8324c84f91 |

The Git blobs are respectively
`4421dd7b1e01a0d5a021ffc13854dbf449e40b82` →
`a75327e048a9d8d9d8d5bb68d4216e30c9cb4508` and
`2f1041c8737cad0d7afa9036eff628f52c788ca7` →
`0fd4dd2dd81beaaa3f1883c346462ee1587fa7ff`.
Replacing the corresponding binary object IDs up through N's tree
objects gives tree `9b928c0bde3999125d1a3b57b5488cba23f64384` for
the three changes alone, excluding this addendum. No E intermediate,
JSON reserialization, driver logic change or regenerated baseline.

## Why no further pin changes follow

* The ten launch gitlinks match N's recursive superproject tree listing.
  Keep the other nine exactly. The gate reads HEAD's vendor tree twice.
  It cannot establish the checked-out nested revision. Require separate
  recursive identity and cleanliness checks before and after use.
  Searches of N outside docs for the old revision and browser hashes
  found only the two browser files. No other tracked JSON names the
  provider. No old runtime blob or source digest pin surfaced.
* All 78 sources rows match N's tracked lengths and SHA-256 values.
  None pins provider source. Keep .gitmodules, Python edges, formal
  closures, document, prepared inputs, task multiplicity and miseBaseline
  `debe8288b858f9379b5c88bd49fe7f4f1ce35653afd0115e7ff2f4dc9b4acd41`.
  Keep all 23 dispatch call inventories, success and refusal sets,
  native selections 6/7/4/3/4, ten mutations, traces and installed cases.
* On both Darwin amd64 and arm64 the seven graph sizes are localweb:test
  16, webauth/local:test 22, webhost:test 720, webcli:test 1028,
  browser_account/replay:test 19, its ordinary build 14 and cmd/noko
  3017. Only webhost:test, webcli:test and cmd/noko select the same 13
  provider files each. Ten are byte-identical. The three changed files
  keep package graphql, ordinary filenames, no selection tags, loads or
  links. Coerce retains core math, strconv and unicode/utf8, execute also
  retains mem and slice, mount imports nothing. The gate propagates test
  selection into imported packages but scans immediate Odin files per
  reached directory. No import reaches the separate graphql/tests,
  replay or verify_lean directories. Neither lower vector is in these
  graphs. Keep all 3,310 odinEdges and every buildGraphs row. Recompute
  actual build input hashes and receipts for changed bytes.
* Keep public sessions at 7/4/5/4 and dispatch at 5/1/1/5 in policy
  order for adoption. Only the later consumer adds web_sessions_ and
  webdispatch cases to reach 7/4/5/5 and 6/1/1/5 under separate custody.
  Preserve discovery and all old names. Retain the separate migration
  ledger comparison, especially registry 198–229, dispatch 168–192 and
  dispatch_test 122–137 and 162–180. Reconcile stale witnesses separately
  before accepting any consumer that shifts them.

## Consumer after independent binding

F exports the exact graphql types and procedures of the policy.

```odin
Root_Result_Depth :: struct { field: string, argument: string, depth: int }
Result_Depth_Server :: struct { server: Server, rules: []Root_Result_Depth }
mount_with_result_depths :: proc(schema: Schema, authorize: Authorize_Proc, host: rawptr, limits: Limits, rules: []Root_Result_Depth) -> (Result_Depth_Server, Config_Error)
execute_json_with_result_depths :: proc(server: ^Result_Depth_Server, principal: rawptr, body: []byte, limits: Limits, allocator := context.allocator) -> (Response, Exec_Error)
execute_single_json_with_result_depths :: proc(server: ^Result_Depth_Server, principal: rawptr, body: []byte, limits: Limits, allocator := context.allocator) -> (Response, Exec_Error)
```

At adoption retain ordinary APIs and nil-rule behavior. Later, keep
webdispatch generic. Validate optional Maybe(gql.Root_Result_Depth)
against its enclosing Query before committing the domain. Copy rules
into the fixed 48-slot Dispatcher backing. Mount once with its used
slice after the root floor, including empty slices. Ordinary mount errors
precede range, duplicate, Query/argument and JSON/Boolean type errors.
Publish only on .None. Use the wrapper's general executor at both
dispatch.odin calls, preserving active request cleanup and mutation sizing
and write semantics. No inner-server fallback or single-root host change.

Only the public runs registration supplies sessionProgress with JSON!,
sessionId String! and includeChildren Boolean! default false. Only its
successful canonical Query with coerced true selects max(execution depth,
2 × ps.ROLLUP_MAX_DEPTH + 3) for that field's raw inspection. Keep 131
within 1..256, ordinary probe plus runs depth 12, all admission, shared
node, width, byte and error limits, grants, merges and liveness checks.
Keep one slot for preliminary read and confirmed tree at 1000 together.

Keep Web_Public stationary through last use. Schema, immutable rules,
strings, contexts and callbacks remain borrowed from stable owners.
No rule destructor. Borrow principal, arguments and body synchronously.
Check allocations, copy projections into request storage before releasing
each local tree and session, unwind partial owners and close dependents
before freeing the host. Preserve scratch disposal, destroy discarded
responses once with the originating allocator and transfer final body
ownership to webhost for staging, wipe and release.

## Evidence and independent gates

The supplied provider aggregate at `.riela/incoming/gfull119.log`
(SHA-256 `a1b5dfc765d80d782d1fab68906669eb6606ccc7c01217bf47ea9901e835377b`)
records F, terminal exit 0, 54 fresh formal results, 740 matching oracle
cases, controls, package checks, 3 lifecycle and 103 API tests and the
loopback example. It shows one 103-test run. Require separate release
evidence for speed. In the same directory gfpre119.log is preflight,
gtt119c.log reports 17 targeted successes and gpush119.log records branch
publication. These lack explicit final numeric status and cannot alone
close gates. Preserve prior failures. No Noko execution verdict here.

1. Before trusting candidate code, independent custody must bind the
   published ref to F and reproduce full provider trees and ancestry
   O→B→E→F including modes, nested pins and unchanged paths. The local
   diffs, manifest and stat cannot authenticate Git ancestry. The chain
   log ends in `PASS` without a numeric exit and grants no gate credit.
   Authenticate the existing provider-root symlink `lean-odin` at all four
   revisions by exact path, mode 120000 and blob
   `f9fc3115e1ec72f7a49f152f37c1df4e11db81a7`. Compare the link bytes
   without following it. Reject any new, moved, replaced or retargeted link.
   Match the review, exact logs, tools, inputs and exits, including
   five models at steps
   12/8/3/7/5 in raven.json order, all invariants, witnesses and replays,
   four proofs, bindings, nine tamper controls, differential, allocation
   and adapter cases. Keep unproven obligations open.
2. Freeze the clean parent as N plus only this independently reviewed
   addition. Independently derive both byte predictions before importing
   helpers. Compare complete trees, index and physical inputs including
   sparse paths. Record modes, IDs, lengths and hashes. Require the exact
   projection above after removing only the design addition, then invert
   to the exact parent. Reject split updates, stale E, extra pins,
   unauthorized links, missing files and ambiguous substitutions.
   Repeat after execution
   against the same checked commit. Drift requires separate review.
3. Coordinator retains full browser-launch controls, installed checks,
   compiler closures on both architectures, package and importer gates,
   safety, modes, ledger and build reuse. Include answergraphql,
   cataloggraphql, configprofiles, both Wrike packages, consolegraphql,
   definitionapi, definitiongraphql and memoryhost, flowapi and consumer,
   graphdoc including replay and runtimestatus, managergraphql, serviceapi,
   webdispatch, webhost, cmd/noko, external consumers and transitive users.
   Retain both full public GraphQL gates and all related checks in the
   policy, including negative controls and current production replay.
4. Independently review and check the composed consumer and held CLI
   comparison before wire credit. Retain both binaries, all modes,
   4/5 and 64/65 edges, exact framing, restart, cuts, direct refusals,
   256/257 recovery and both lower vectors. Preserve final aggregate and
   release gates. Record foreground log paths and terminal statuses by
   commit, pin, tool, mode, selection and binary. Partial or timed-out
   evidence stays open.

No new state machine or exact algorithm arises from this binding.
Only a genuinely new machine requires an additional reviewed Quint
invariant, simulation, model check and production replay, or a new exact
algorithm a reviewed Lean theorem, proof and controls. Preserve existing
obligations in either case. This amendment used read-only inspection of
the supplied evidence. No adoption or verification was performed.
