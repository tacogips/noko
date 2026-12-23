# Loop baselines and gate regression

First design. Implementation waits for explicit approval from read-only design review.
The reference is Rust at `a5e62e1aa6e2420f1a24de437dcba95ebf516340`.
Use `session/baseline.rs` for selection and reports, `session/gates.rs` for
receipt eligibility, `supporting.rs` for ordering and `loop_baseline.rs` for persistence.

## Ownership and authority

Add one guarded call in `odin/cmd/noko/main.odin` for the exact pairs
`loop baseline`, `loop findings` and `loop regress`. Preserve every existing
line in order. Leave all other verbs, including diff and consumption views,
to their owners. Keep parsing, diagnostics and JSON in a small CLI adapter.
`odin/loopbaseline` owns pure bounded decisions over `loopviews` values.
Its private storage adapter in a separate directory owns Hako and transactions.
Only the CLI composes storage with the frozen Darwin runhost reader.
Keep IO, native handles, providers, transport and fixtures out of the decision package.

Require an explicit local launch scope for data commands. Use a private run
root, a pinned workflow definition digest and up to 8 distinct grants of
positive run ID and exact revision from 1 through 4096. Pass these as
`--root PATH --definition HEX` with repeatable `--grant ID@REV`.
Use canonical decimal numbers and 64 lowercase hex digits. These are local
adapter inputs. Rust used an ambient session store. Never infer a grant from
a stored row, session argument, directory listing or latest revision.
Reject missing, duplicate, unused or conflicting authority. Demand the union
of the referenced old and new sessions once each. Require at least one
grant for any session read. Only show, clear and regress on an absent
row may finish with zero grants. Establish absence from the pinned store
alone. Refuse supplied but unused grants even on this path.
No implicit home, database selector, grant acceptance or run mutation.

Use one shared `loop_reader_open` interval. Load each demanded grant through
`loop_reader_load`, project with frozen `loopviews` and enforce its batch
checks. Require equal definition, four steps, verifier and both limits.
Only successful closed Review and valid Accept receipts produce gates.
Keep closure order and the 128 row bound. Reject invalid mappings and
overflow. Confirm every demand again with `loop_reader_confirm` immediately
before commit or publication. A failed read poisons the operation. Never
claim, repair, advance or write evidence.

## Durable invariant

Each private owner root has at most one live baseline per definition.
Use a fixed owner-only SQLite file separate from run files. Bind it to the
root identity. Validate owner, modes, regular files, links, sidecars and
schema before use. Refuse unsafe paths, foreign stores and unknown versions.
Use the pinned Hako SQLite archive only. Bind values. Store the full contract,
session ID, revision, canonical ordered gate evidence and nullable note.
Encode unsigned IDs losslessly. Validate types, lengths and ranges on reopen.
Keep a monotone generation across clear to detect delete and recreate races.
Reject wraparound. Never reinterpret corrupt data as an absent row.

Read the expected generation and row. Under the shared run lock take
`BEGIN IMMEDIATE` for writes and reread both. Require exact equality.
Revalidate the existing row against its live granted projection, including
on clear and forced replacement. Validate the proposed session independently.
Stage one conditional change, check its affected count, repeat the ownership
and evidence checks and commit under the lock. Force bypasses only the
existing-row refusal. Two writers observing one generation can commit at
most one change. Return busy or stale to the loser without automatic retry.
Read commands check a consistent snapshot and settle the reader before output.

Roll back on any precommit refusal, cancellation, allocation or SQL failure.
Preserve every other row and all run bytes. Never report success before
durable commit. Report uncertain commit or postcommit cleanup failure
explicitly and require reopen before retry. Never issue a compensating delete.
Borrow argv and root until close. Copy SQLite columns before stepping or
finalizing. Use caller-owned bounded values and checked allocator cleanup
on every path. Finalize statements and close all handles even after failure.

## Command contract

Use compact JSON with recursively sorted keys and a final newline.
Send errors to stderr without partial reports or private data. Success exits
0. Bad syntax exits 2 before IO. Reject extra arguments, duplicate scalar
flags, missing option values, empty IDs and valued booleans. Operational
refusals exit 1. Missing required session operands follow Rust command
errors and exit 1. Help and bare `loop baseline` print usage without IO.

* `baseline set --session ID [--note TEXT] [--force]` requires at least
  one gate. Refuse an existing baseline even for the same ID unless force
  is explicit. Preserve supplied UTF-8 text and whitespace with JSON escaping.
  Reject missing text and empty attached values. Omission stores null and
  removes any earlier note on replacement. Set and clear succeed silently.
* `baseline show` emits `note` and `session`. Missing baseline exits 1.
  `baseline clear` removes only the validated row. Confirmed absence is
  an idempotent success. Never pick the first of ambiguous rows. Rust lists
  workflows for non-set actions. Here the explicit pin narrows that lookup.
  Restrict mutation options to set even though the Rust catalog also lists
  them for show and clear.
* `findings ID` flattens blocking findings in gate and finding order under
  `findings`. A confirmed session with zero gates gives an empty array.
  The current reader exposes no finding payloads. For recorded gates
  return an explicit unsupported-evidence error until a durable backend
  supplies them. A rejection alone cannot supply a finding.
* `regress` exits 4 for no baseline or no candidate evidence. A missing
  referenced run, invalid baseline, ambiguous selection or zero matching
  gates exits 1. Emit `baseline`, `compared`, `regressed` and `session`
  only for a valid comparison. Exit 3 for regression and 0 otherwise.

Rust selects the newest distinct same-workflow session created at or after
the baseline. It skips empty candidates and stops at the first with gates,
even when none match. The frozen host lacks creation time and a complete
session index. Support a scoped comparison with exactly one distinct
candidate grant alongside the stored baseline grant. Baseline alone gives
no candidate. Refuse multiple candidates. Describe this as an explicit
pair in help. Never infer chronology from ID, revision or grant order.
Automatic latest selection, legacy singleton migration through Rust snapshot
headers and authored workflow IDs across definitions need another backend.
Refuse such requests and preserve legacy data.

## Comparison and proof obligations

For each candidate gate find the last baseline occurrence with the same
gate ID. Within an identical local contract use the gate step as identity.
Count each matched candidate occurrence. Ignore unmatched occurrences.
Compare new against old lexicographically by decision rank, high, medium,
then low unsigned 64-bit counts. Accepted, Skipped, NeedsWork and Rejected
rank 0 through 3 respectively. Greater means worse. Any worse pair wins.
Rust uses trusted receipts with accepted output and default parsing here.
Local Review Passed and Accept Accepted are favorable and Review Rejected
is adverse. Compare those local decisions only. Equal local decisions tie
in this projection. Label the scope in help. Never synthesize severity
counts, skipped decisions, needs-work decisions or authored gate IDs.
Full severity comparisons require richer committed evidence.

Prove in Lean that a validated nonempty match set reports regression iff
some candidate's last matching old score is strictly smaller. Prove the
local projection separately by restricting the order to the available
decision ranks. Prove invalid ranks, invalid presence tags, stale grants,
contract mismatch and zero matches cannot produce a successful comparison.
Prove refused writes preserve the row and generation even with force.
Check raw input domains before conversion. Run warning-free proofs and
executable boundary examples including zero and maximum counts. No holes,
new axioms or unchecked casts. This proves decision laws only.

Model absent and present rows, note, generation, two writers, pins, grants,
ordered gates, read confirmation, failure, rollback, commit and reopen in
Quint. Record each operation and inputs from init onward. Check isolation,
refusal stability and comparison results. Replay deterministic ITF witnesses
through the public Odin transitions from an independent consumer. Derive
actual state from inputs alone. Compare row, generation, reason, count,
verdict and exit after every step. Require witnesses to kill compiling
mutants that admit stale revisions, bypass force, deny valid force, ignore
contract mismatch, select the first old gate, reverse ordering, accept zero
matches or publish a failed write. Retain seeds and minimize real divergences
under tests. Model replay cannot certify SQLite or filesystem behavior.

## Acceptance and integration

Add only `verify:loop-baseline` to `tasks.test.depends` in `mise.toml`.
Preserve all existing tasks, flags, routes, Sonnet 5.6, gitlinks and proof
gates. Require pinned Hako, Odin, Lean, Quint and Raven tools offline.
Fail on missing prerequisites, skipped witnesses or incomplete logs.

1. Check direct and transitive imports with the package helper. Compile
   an independent consumer and reject private API access. Inspect native
   linkage for Hako and exclude system SQLite and Turso. Check dispatch
   order and reject fixture IDs, canned answers and test branches in product.
2. Run the linked CLI in debug and `-o:speed` against synthetic committed
   review journals from the production writer. Assert exact streams and
   exits. Reopen in fresh processes after set, duplicate refusal, forced
   replacement with escaped text and without note, show and repeated clear.
   Vary IDs, roots and pins. Test malformed syntax, empty gates, unsupported
   findings, ungranted and missing runs, stale revisions and ambiguous scope.
3. Exercise Passed to Rejected, the reverse, ties and repeated reviews
   where a later improvement cannot cancel an earlier regression. Test
   partial overlap and disjoint gates through the public comparator when
   the writer cannot produce them. Check severity precedence and timestamp
   selection only against the corresponding richer contract. Keep those
   backend gaps open. Never count model cases as CLI coverage.
4. Synchronize competing processes at one generation. Exercise busy,
   changed evidence, pending journal, corrupt row, failed allocation and
   aborted SQL before commit. Compare reopened rows, notes, generation,
   other workflows and evidence bytes after refusal. Restore only injected
   fixture changes and repeat a valid operation. Check leaks and handles.
5. Resolve the build root with `python3 -B scripts/odin_paths.py` before
   changing HOME. Use the AGENTS private run for TMPDIR, TMP and TEMP.
   Separate private Raven build, trace and fixture directories. Confine
   HOME, XDG, databases and child processes to isolated fixtures. Use no
   live providers, credentials, user data, GUI, network or external services.
   Reap owned children. Clean only created paths without globs or symlink roots.

Verification owns the HEAD whitespace check, both single-threaded Odin vet
checks, the four frozen dependency digest checks and
`mise run --jobs 1 verify:loop-baseline`. Record final exit status and
complete log path for each. The coordinator runs `mise run test` after
integration. No check or approval is claimed here.

## Implementation and integration notes

`odin/loopbaseline` holds the decisions, the Lean proof and the Quint model.
`odin/loopbaseline/store` owns the file `loop-baseline.sqlite` in the run root.
Its package name is `loopbaselinestore` because linked package names are unique.
`odin/loopbaselinecli` owns the grammar and composes the frozen reader.
`odin/cmd/noko/main.odin` gains one import and one guarded call.
The gate is `tests/loop_baseline/check.py`.

Run authority comes only from `--root`, `--definition` and `--grant`.
A note holds at most 4096 bytes of UTF-8.
A baseline file copied to another root is refused.
The file is also bound to the root device number. A volume that returns under a
new device number is refused and needs a reviewed rebinding step.
A process killed during the first creation can leave a private
`.loop-baseline.tmp-` file. No command removes it.
Operator discovery and root help do not list these verbs.

Behavior that needs a richer backend stays open.

* Finding payloads and severity counts.
* Skipped and needs-work decisions and authored gate IDs.
* Automatic selection of the newest candidate by creation time.
* Legacy singleton migration and authored workflow IDs across definitions.

The gate does not exercise allocation failure or an unknown commit outcome.
Partial and disjoint gate overlap is checked through the public comparator only.
