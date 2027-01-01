# Bind the three CLI count changes to the browser launch lock

## Decision

Keep one complete configuration digest. After independent approval, change
only the value of top-level `miseBaseline` in `tests/browser_account/launch.json`
and the corresponding `MANIFEST_SHA256` literal in `tests/browser_account/gate.py`
in one commit. The existing mismatch is the intended refusal of an unpinned
configuration. Leave the comparator, its two calls and all task definitions
untouched. This document grants no acceptance.

The fixed inputs are Git blobs at these revisions. Digests throughout are
lowercase SHA-256 hex.

| Input | Revision | Raw mise.toml |
|---|---|---|
| P | `302f2116d7a69518fa8c08da40cb43f412426e4a` | `5a7a2b131031856e0d904a829fde58a3122b5803e8e395062498e776a532371a` |
| C | `53943b3295511c9a8af18d74f21c24be63b1494c` | `613959de6b6ce8e1f53cf3e3108efd4bf03272a9408e19e8a2b443e7f15b605f` |

[CLI selection acceptance counts](cli-selection-acceptance-counts.md)
owns the bodies and the three other changed files, `tests/cli_selection_counts.py`,
`tests/help_guides/check.py` and `tests/test_completion/check.py`. Keep the
original eight plus one guides, same selected five main, and independently
for Docs read and write the original 26 plus two and the same two registry
tests. Keep the same-log status, completion, exact names, downstream checks
and mutation requirements. The task digest covers references to scripts.
It cannot establish their contents or execution.

## Authority and interface

`.github/workflows/verify.yml` calls `mise run test` on macOS.
`test:release` sets `ODIN_CHECK_RELEASE=1` and invokes the same test.
The 297 direct dependencies of `tasks.test` include read, write, help
and browser launch at zero-based indices 246, 247, 271 and 296 respectively
in both inputs. These are sibling requirements. The first three consume
`scripts/test_completion.py` and `tests/cli_selection_counts.py`.
`verify:storage-soko` and `verify:specialist-serve` call
`tests/test_completion/check.py`, which reads the task bodies for offline
shell controls. Neither those controls nor the artifact inventory replace
the browser gate.

Preserve the [mandatory launch entry](browser-launch-gate.md) exactly.
`tasks["verify:browser-launch"]` has only these three fields.

* `depends: list[str] = ["noko:raven"]`
* `shell: str = ".raven/raven builds run -- sh -e -c"`
* `run: str = "python3 -B tests/browser_account/gate.py"`

The no-argument Darwin root entry `main() -> int` calls
`load_manifest() -> dict[str, object]` (regular file, raw pin before
unique-key JSON decode, invalid constants refused, version and build plan),
then `check_inventory`, `closed_context` and `check_graphs`. After installed
checks it repeats inventory and graph checks and requires the same wiring
boolean from a second `closed_context`. Keep the recorded mise input,
final driver and manifest identities, commit, cleanliness, gitlinks,
children, retained inputs and corpus checks. No new caller or public API.

Existing contract in type notation, without adding annotations to the driver:

* `sha(data: bytes) -> str`, `key(value: JSONValue) -> str`, where JSONValue
  is a JSON scalar, list of values or string-keyed dictionary of values.
* `closed_context(manifest: dict[str, object]) -> bool` borrows the pinned
  manifest (`miseTask` as above, `miseBaseline: str`). Each call owns a fresh
  parsed configuration. Only this local tree is mutated. Return wiring
  presence on successful comparison. Failed requirements raise `GateError`,
  and read, parse, shape or lookup errors must fail the invocation.
  No default success, alternate digest or persisted normalized tree.

## Independent derivation and exact difference

For review use `tomllib.loads` on each entire UTF-8 mise text with the
gate's `Path.read_text()` newline semantics. Reject malformed or duplicate
definitions. Compare **before** normalization. Define a path as a tuple
of literal string keys and zero-based integer array indices. Require
identical concrete types at each node (including bool versus int), same
dictionary keys recursively, same array lengths and order, and identical
scalar values except for the following three replacements. Require all
three, each an existing `str` on both sides. Fingerprint the decoded run
string encoded as UTF-8, retaining its final LF, without JSON quotes,
trimming, interpolation, shell evaluation or an added newline.

| Path | P bytes and digest | C bytes and digest |
|---|---|---|
| `("tasks","verify:help-guides","run")` | 1246 `b46e4139534730560a792c820a1ccb41b0d279aaaf4420f9de825b2cb55ba123` | 1793 `f17d4a035f74286dc75579c16f3d30ada4e16e5c349b504db75067a4fd0694e5` |
| `("tasks","verify:gdocs-read","run")` | 1780 `12438f8a0bb028fa63173344bd533de1f256ac4ba5efb165242c45e3c3723537` | 1963 `da930ddfa5803551b0509f02630a4f132e36b528696cc66f7069e30ef5430f48` |
| `("tasks","verify:gdocs-write","run")` | 1930 `e7c53d124d95681978072bb9dd43bafa954023ea9f1e25aed0c203e3b6d60ce1` | 2113 `b7630e1fd2b3dfdd9dbba3a97384e2dc9b742d48196ac710e9172efe8eba19ea` |

Define K exactly as the driver's `key` using
`sha(json.dumps(value, sort_keys=True, separators=(",", ":")).encode())`
(default ASCII escaping, UTF-8, no terminal newline). For a review-only
cross-check, K of either full tree with just those three leaves deleted
is `301a6289f84de348e252bd53dd607801b1c875ed27cf7aa101830052b7e20c26`.
Never delete these leaves in the gate. Replace the three P strings with
the exact C strings and require recursive typed equality with C. Reverse
the replacements and require P. By induction over the common keys and
ordered indices, every non-replaced leaf and every container is preserved.
An extra edit outside the triple breaks reconstruction, and a partial,
swapped or modified replacement fails the fixed path/value pairs.

For the actual baseline use all 338 tasks as input. Pop only the browser
task, require equality to `miseTask`, require exactly one matching test
dependency and remove that occurrence. Apply K to the **whole** residual
configuration including all 337 remaining tasks and 296 dependencies.
Both inputs must be wired. The original standalone unwired branch still
requires no dangling dependency and the same baseline. It returns false.
Neither that branch nor moving the single browser dependency (whose
position is erased by removal) satisfies the reviewed wiring. Enforce
the original append position, presence and unchanged raw mise bytes at
review. Comments and key presentation also lie outside structural K.

| Quantity | Before | After |
|---|---|---|
| `miseBaseline` | `ce80b828114d13dedd22055919a8c4ed93e12434f540257c5b00d4f99dc075be` | `048fe94ac000e065ac9f07160425d0d3a4b7f376b3628462f840214bf4ea3089` |
| Raw launch.json and matching driver pin | `905fa902b1e14d0f94ce351446cccdc6ccba1f23c9037203d83a5dc505dc8d2c` | `33453797cb77d9cf5f3099a46b604fd4d776af2e96883920a3f7aa256b53c166` |
| Raw gate.py | `f38d0a715776b55da3d1a802f113603d29de5e7a5d43dba104d56191065d66bb` | `ae7004ba2b4883417538fbfbd8ad88fad30d4fd9cfdfce654ed43d4f58f62213` |

P and C both carry the before lock and driver. Derive the after lock by
replacing exactly the 64 ASCII bytes of the unique top-level field at
line 559 between `prepared` and `miseTask`. Preserve all 1,280,798 bytes
in length, member and array order, whitespace and final LF. Hash those
raw bytes directly. Substitute that result once in the driver at line 23.
Require byte equality outside each literal, including both architectures'
build graphs, edges, source rows, test controls and witness order. Never
serialize the lock with K. The independently reviewed commit binds the
driver itself. No rolling refresh, history lookup or exception at runtime.

These figures are source calculations using local TOML conversion and
compact sorted JSON for the configuration and literal byte substitution
for the pins. The old calculation reproduces the pinned baseline.
Independent reproduction with the exact Python semantics above remains
required. Under the existing SHA-256 identity assumption, a different
canonical residual configuration fails the single pin. The full typed
comparison and byte restrictions close the normalization gaps at review.

## ITC98 and acceptance remain open

ITC98 already has a different graph. Do not transplant this raw lock,
its driver pin or a graph from this branch. Require an independent
reviewer to establish the exact integration parent and original acceptance
record first. Trace every intervening change from the accepted inputs
through its prior approval, specific delta, retained evidence and resulting
pins. Reconstruct that parent byte for byte, including both Darwin graphs
and all test and production edges under [CLI selection](cli-test-selection.md).
An observed checkout alone cannot supply expectations. Stop on missing
acceptance, unexplained drift, overlapping body changes or an unmatched pin.

Only on that established base independently repeat the three directed
replacements, original baseline comparison, full reconstruction and
single-field raw substitution using the approved parent order. If already
applied, establish the pre-count input from reviewed history and compare
forward exactly once. Graph-only differences preserve the configuration
hashes but change the raw pin. Any different task context needs its own
explicitly reviewed before/after values. Record exact integration revisions,
raw hashes and byte diffs for separate approval before editing. No automatic
rebase, combined graph repair or authority for a fourth change.

For later coordinator review use isolated data comparisons without running
task bodies. Require P/old and C/new wired, C/old and P/new refused.
Check a missing replacement, a one-byte change inside a permitted body,
an unrelated task, a changed shell, a reordered ordinary dependency, a
type substitution, an extra top-level key, duplicate or dangling launch
dependency, changed launch task and mismatched manifest/pin. Require
review refusal for absent or moved wiring and raw-only drift. A reordered
lock must fail its raw pin. Preserve the pinned control inventory including
`test_gate.py`. These are proposed observations only.

Reuse intact evidence only for identical covered inputs. Leave all original
count, safety, package, formal, replay, mutation, installed, release-mode
and final integration obligations with their coordinator and independent
reviewers. Keep Formal A, Current A and Production A separate. Record exact
revision, inputs, commands, final statuses and complete log paths for actual
checks. Missing, stale or incomplete evidence stays open. No broad reruns
or acceptance follow from this design. Fixed configuration comparisons
require ordinary controls only. A genuinely new state machine would require
a Quint invariant, simulation, model check and replay, and a new exact
algorithm would require a Lean theorem and proof. Neither arises here.
No Odin lifetime, package, scheduling, formal or runtime changes are proposed.
