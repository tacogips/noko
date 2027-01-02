# Stage D session test imports

## Decision

Amend only the session test “as prefix” requirement in “Subsequent test and
process inputs” of `current-ledger-witnesses.md` at
`e6e156f79461f79c4e0eeac9578e355447586529` (incoming copy and reviewed blob
`a8c5bca4126571549d7629b367ac05c734a6202a`). Require the exact insertion
and append below in both directions. The six imports are the sole conflict
with the parent's source preservation rules. A literal prefix fails at line
5. All 234 original lines survive byte for byte, including the test and
Darwin directives, package, spacing, old imports, fixtures and assertions.
This exception applies to one pair of blobs only. Keep dispatch's literal
prefix and every other parent requirement.

I compared the complete tracked C→D delta. Parent C
`b34a2dedbfe7b1716328b313cfcda3a8740de2ec` and D's actual ancestor
`9d4409bf3a62ca8458254f1a637df6d21a83cf48` share tree
`ad4c28855ba8fdf970c58ae40e5c6f5bc93c2d25`. Keep their commit identities
distinct. D is `9f6193715b781fe4a80df74cf3823cef27ee1c18`, tree
`62ca5191c8d020cf1dcc6e66376e96d9e760b366`. The six paths below account
for all differences. B→C remains exactly the parent's three production
files. No production, provider, gitlink, tooling, selector, witness, report
or test edit is authorized by this addendum.

## Exact native test bytes

Require regular 100644 Git blobs at the exact paths. Use raw bytes with
one-based inclusive LF-terminated lines, preserving the final LF. Compare
full bytes, lengths, line counts, Git object IDs and SHA-256 independently.
S denotes `odin/cmd/noko/web_sessions_darwin_test.odin` and T denotes
`odin/webdispatch/dispatch_test.odin`.

| File | Lines | Bytes | Git blob | SHA-256 |
| --- | ---: | ---: | --- | --- |
| C S | 234 | 7868 | `b9255f7e763205d2bdc7d995dae0a236b39e82b9` | `ed8383ef42d1615ad75070228ef4ab0e410411cf9451559c65db7277fb62b92e` |
| D S | 856 | 39460 | `0fa66ec68c28f28825b9aa1cba28b18812788ff7` | `0c3f14be8f8ee6735e246589e76cd275c154d68e0aa72ea15fb32ddaab4539c8` |
| C T | 215 | 8699 | `261e0e5f2fd61b9a5f314904600bc6316a785891` | `34cb762a056ce85c5817c3109d3e36cc397c7a44d4460dae62d142337a3f27ef` |
| D T | 1073 | 48168 | `484b6e212b9cec044b8c2059b5880739167aff7e` | `429c7d3a905f8008dde82edfbbd7c5925b1c5115185c0fd56a70cbf06b198006` |

Insert the following exact lines once in S, in table order after the
indicated **original** line. Each literal includes one trailing LF.

| After C | At D | Literal | Use in D |
| ---: | ---: | --- | --- |
| 4 | 5 | `import "core:encoding/json"` | typed reply parsing at 522 |
| 5 | 7 | `import "core:mem/virtual"` | parse arena at 519–522 |
| 5 | 8 | `import "core:strconv"` | decimal ID at 475 |
| 6 | 10 | `import "core:sys/posix"` | private scratch at 660 |
| 7 | 12 | `import ins "../../instances"` | injected instance executor at 345 |
| 13 | 19 | `import gql "../../../vendor/odin-graphql/graphql"` | mounted rule at 368 |

The concatenated six lines are 179 bytes,
`a65cf3f81b84fbed9302780d93e8c342d573f755c3842aa3b3063fa627857172`.
For historical D S, require the resulting 240 lines (8047 bytes,
`1e62c7e66569bdc398e986ed58a64a8e903327b4ea493f25108b839d708cdfc4`)
followed by exactly the reviewed D S lines 241–856 including the leading
blank line (616 lines, 31413 bytes,
`d73c8decc24f551834fe40080255927a46b4f466fe42e2b79fbe803fd3018b3e`).
Use the pinned D object for the suffix independently of the candidate.
For the inverse, verify and remove that exact suffix and the six exact
lines at their D positions. Concatenate D 1–4, 6, 9, 11, 13–18 and 20–240.
I obtained the C S length and SHA-256 above. Require exact equality to C S.
Reject generic import stripping, subsequence matching, moved or duplicated
lines, alias changes, formatting changes and any extra bytes.

For the descendant reply reader, retain historical D S as the exact preimage.
The canonical test revision `9858620f740b90eb4f3bc7ac7f2a562d336af160`
has parent `fd9a01dc6db49e696d8cceaa1bff055fd99d9d7c`, whose S is
byte-identical to historical D S. Against that parent the revision changes
only S. Apply the independently reviewed pins from idread130r.

| S bytes at the canonical test revision | Lines | Bytes | SHA-256 |
| --- | ---: | ---: | --- |
| Full file | 941 | 42728 | `4dd2d32323fca633a1bddc298f824462d29bd54956caa297e3841312a894634b` |
| Suffix 241–941, including the leading blank line | 701 | 34681 | `cdfbc194beb73b0c6d48a0579e8ef5bb922e01c9dde5fdbbeab3107d58539f9e` |
| Helper append 857–941 | 85 | 3267 | `5be68b27c117581ec3158d847411f54c7108914dc09cebbb58ec8f08f2d6aaaa` |

Require mode 100644 and full Git blob ID
`6b639bcef989bceb6116cfc4bc43b4a130515e8c`. Use this pinned object as the
independent source of exact suffix and helper bytes through the final LF.
Require the unchanged 8047-byte prefix through line 240, followed by that
exact suffix. For the forward comparison with historical D S, replace only
the RHS of line 522, from
`json.parse(transmute([]u8)reply, .JSON, true, virtual.arena_allocator(&arena))`
to `descendant_parse_reply(reply, f.edges, fields, virtual.arena_allocator(&arena))`,
and append the exact helper after line 856. Compare the full result byte for
byte to the pinned blob and the candidate. In reverse, verify and remove
exactly lines 857–941 and restore the historical RHS at line 522. Require
byte equality to historical D S (`0fa66ec68c28f28825b9aa1cba28b18812788ff7`).
To invert the canonical S directly to C S, verify and remove exactly the
pinned lines 241–941 and the same six exact import lines at 5, 7, 8, 10,
12 and 19. Concatenate lines 1–4, 6, 9, 11, 13–18 and 20–240 and require
byte equality to C S (`b9255f7e763205d2bdc7d995dae0a236b39e82b9`).

For T require C T verbatim followed by pinned D T 216–1073 (858 lines,
39469 bytes, `d2ccf63f7185679ce685731f5051aa6a6c3afd3ec1ec14d543c70ee4640571da`).
Removing only that exact suffix must recover C T. The corrected runtime
bindings at T 362 (`digits`) and S 572–573 (`lists`, `ends`) lie entirely
inside the appends. Reject the earlier constant forms. Preserve 12/13 input
depth and all original bounds.

Require exactly one file-level `@(test)` per listed declaration, immediately
above it, each with signature `proc(t: ^testing.T)`. These are declaration
lines in source order. Keep literal harness order independently.

| C → D | S declaration |
| --- | --- |
| 148 → 154 | web_sessions_filters_by_the_legacy_grammar_before_any_read |
| 172 → 178 | web_sessions_project_the_confirmed_snapshot_and_progress |
| 194 → 200 | web_sessions_keep_health_refusal_and_list_bounds |
| 223 → 229 | web_sessions_roll_up_children_in_one_slot |
| new → 687 | web_sessions_descendant_wire_policy |

| C → D | T declaration |
| --- | --- |
| 90 → 90 | webdispatch_registration_refuses_collisions_and_freezes |
| 122 → 122 | webdispatch_reads_spend_one_slot_per_included_field |
| 139 → 139 | webdispatch_mutation_is_sized_then_written_once |
| 162 → 162 | webdispatch_refusals_change_nothing |
| 199 → 199 | webdispatch_allocation_failure_releases_and_recovers |
| new → 1065 | webdispatch_result_depth_is_field_local |

The existing test runner owns `t`. The synchronous S fixture lends its
stationary context and request data through the call, clears the thread-local
instance pointer on return, closes mounts before their backing data expires,
and releases replies with the original allocator. Parsed values expire with
the local arena. Keep private scratch cleanup. The dispatcher owns rule
storage through close. No new API, allocation owner or execution path.

## Exclusions and independent custody

The other four 100644 paths must match the separate reviewed changes in
both directions. Require exact old and new blobs, restoring absence for
the addition. No other path or mode change belongs to C→D.

| Path | C | D |
| --- | --- | --- |
| tests/graphql_dispatch/check.py | `2ff80d7b88b784300d41e1ba0d06119a6f228bd8` | `9a7c575ef6632eff46368b7d6fab86c05d717f03` |
| tests/graphql_public_sessions/check.py | `f3feb4e1109ce12cf3d7cfb356621aba3f3b5dd2` | `8708d108ccd089d1bb505acb64fc7d5380fe95a3` |
| tests/graphql_public_sessions/cli.py | `dea4b8fa686f9932a50f3491c0aaf2921fafb2a6` | `326d05bc41d51832e945a1f7478dd9bcb277b881` |
| docs/migration/descendant-progress.md | absent | `f4a8c0088409080e6138166079db1b44254d7458` |

Only the two new names join their respective lists at dispatch line 35
and sessions line 64. Preserve all old names, order, packages, filters,
flags and counts 5/1/1/5→6/1/1/5 and 7/4/5/4→7/4/5/5. Retain both lower
vectors already in B. The parent's CLI preimage is C's 282 lines. D has
the exact 1056-line candidate (`8bc9971bf94d57d662355260099265b36fa45dec7ff338cb8542482e9f1fc2fa`).
Incoming `review-held-public-session-harness.json` releases that source
for composition only. Keep its runtime obligations.

In `scripts/migration/audit_ledger.py`, `definitions` at 1004–1008 skips
both test stems before reading imports. S has no explicit read. T is
explicitly read by `capability_consumer` at 2050–2051. `Sources.read(path:
str) -> str` caches the whole UTF-8 source. `Sources.span(path: str, first:
int, last: int) -> str` cites inclusive lines with endings and a 16-hex
SHA-256 prefix. Keep frozen `LineWitness(path: str, first: int, last: int,
sha: str, claim: str)` and `witness(sources: Sources, spec: LineWitness) ->
str` unchanged. Preserve T 122–137 #eb665c7717e3e430 and 162–180
#8dd9db3863ad221d, including separate execution of 185–195. Only T's
whole-file input changes. Require S, both inventories, both process CLIs
and the new design prose absent from ledger inputs and citations. Keep
progress-ok in tests/session_activity/check.py. Re-enumerate the entire
source set to catch additions outside the old map.

## Projection and acceptance remain open

Retain the parent's A baseline, B cursor repair including both unique guard
mutants, C registry repair, all witnesses, fixed spans, task bindings,
selector reach, findings and independent controls. Incoming `lproject126.log`
and `lproject126-D-digests.json` supply predictions only. Require these
successive changes and no others.

| Stage | Raw checkout substitutions | Changed group SHA-256 |
| --- | --- | --- |
| B | 14 modifications including mise.toml and two additions | inputs `6184f1cd5672d05539d4e91e3c426cd85e288c6d774dd27f48f6a3002bd56d39`, witnesses `31e4bdc64bf09a2ba8e1c3cf684f918bb429723bbe184bc62fe7ec060e371826`, cli-differences `7d1c657539d159aa543751c846892cb7332a16b4df82df159990116af9f07081` |
| C | three production substitutions | inputs `3f460f8b6c09e779915ef90758e574a220a39c6c127fc6741bd56e1f3ce60865`, capabilities `21ec570f5a959e2fa9ad0e43539822f92d657c1675765bb57c3d558da6b6f9c0` |
| D | T only | inputs `aec737b03374b0f525884c6e369246d72978b9f27294a461e91cafbe599bd08e` |

Require only cursor-entry 712–724 #b122d72e19332a9c and the final D48
handler at B, then only subsystem:RielaGraphQL handler zero 205–241
#d65b8de478e58ded at C beyond raw map changes. D inherits both. Compare
all 15 groups, findings prefix and every unchanged report byte. Keep 996
checkout keys after B, unchanged pinned Rust map and mise.toml excluded
only from baseline checkout. Invert each projection to the complete prior
canonical bytes. The supplied compact sorted UTF-8 JSON with final LF has
these projected SHA-256 values in A through D order.

```text
5e3a4b8ec92307c13f261869d6eed08f7a7ef0277f09c48707ba4b8a36d73c6d
3abb8ceb4eb47a93a704459f40a597382e0456e6ad397f98fbd3485171ff1e8e
fa2ca2be45f46f675df2a4a8ba87863b97077fa6d463a9fd6bb7db3fcbb85567
a62728bd870263fdcdc20fae893ee54f397797d32f7ca3c6256bf0089d9f2cfd
```

These projections retain baseline metadata. Independently bind the actual
commit and six audit_inputs. Require the complete A evidence and clean
tree, index and physical comparisons including sparse paths. Stop on any
unexplained difference. The incoming projection checks paths already in
the map and cannot establish fresh discovery or the S inverse by itself.

Incoming `review-ledger-witnesses-before-sessions.json` covers the parent.
`review-session-constant-correction.json` covers D source. `dpre126.log`
records the nine B→D paths, reversal, pins and browser graph checks
(exit 0). `dtweb125.log` and `execute.log` record six successful dispatch
tests at 5b3dad3e1 (compile and execution status 0). Neither that subset
nor earlier package checks establish D main tests or integrated acceptance.

The coordinator retains every parent gate, including all 31 ledger methods,
negative controls, repeat-equal reconciliation, validate_results,
compare_report and atomic commit-bound audit.json with path and SHA-256.
Keep both public GraphQL gates, counted fatal-memory tests, CLI and restart
cases, all depth, capacity and recovery controls, both prescribed modes,
compiler closure, importers, package, safety, browser, operation and mode
checks, formal controls and current replay. Preserve final integration,
full suite and release gates. Require exact inputs, checked commit, tools,
modes, complete foreground logs and terminal exits. Reuse only intact
matching evidence. Missing or incomplete evidence leaves the gate open.
No new state machine or exact algorithm arises from this byte comparison,
so no additional Quint or Lean obligation arises. All 2,315 records stay
open with their original facts, links and verdicts.
