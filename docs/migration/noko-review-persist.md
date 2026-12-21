# R3-F2 durable review

First design for [R3](runtime.md#r3-extend-the-running-coordinator) and
[RC7](recovery-cases.md#rc7-review-requests-changes-during-unattended-execution).
Implementation is blocked until independent read-only design review explicitly
approves this contract. All checks below are pending.

## Entry and ownership

Proposed Darwin syntax uses the existing review suffix including all four
role IDs, explicit launch grant, driver, workdir, home and final plan file.

    noko workflow review-run --store ROOT --run-id ID --verifier-contract PATH [--resume] REVIEW_SUFFIX

Use runhost root and canonical ID checks. Create exclusively by default.
Resume requires an existing review run, the same definition, roles, policy,
driver and workspace identity and a fresh grant. Forbid limit overrides on
resume. Never turn a missing run into a new one. Reject ordinary resume of
a review journal before dispatch. Keep the existing no-store route, help,
tests and release diagnostics unchanged. Reject misplaced or duplicate flags,
skip, model, provider shortcuts, file flags and unsupported graphs before
effects. Keep usage exit 2, operational failure 1 and accepted success 0.
Report only committed IDs, counters, revision, pending role and bounded
cause codes. Output failure cannot undo a commit.

* Branch only on leading `--store` in `planhost/cli/review_cli_darwin.odin`.
  Put durable parsing and host wiring in `review_persist_darwin.odin`.
  Reuse strict snapshot, grant checks, `local.review_shape_valid`, projection
  and the leased review driver. Require one literal seed and four distinct
  agents with explicit limit and exactly the existing branch order.
  No inferred edges, fallback, nested execution or topology edits.
* Keep `flowplan/local` as the plan adapter. Its ephemeral `review_advance`
  owns a private scheduler and takes convergence as input. Never run it
  alongside the durable scheduler. Use `flowrun.review_bind`, `review_issue`,
  `review_settle` and `review_fail` on the single runstate scheduler.
  Seed Verify directly as in `review_attempt`. Never infer a route from text.
* Add pure review transitions in `runstate/review.odin` under prepare and
  rebuild. Use a tagged review format in `runstore/review_codec.odin`.
  Keep existing bytes and ordinary transitions unchanged. Reject unknown
  versions, noncanonical fields and oversized records before allocation.
  Recompute successors from validated inputs on replay. Never serialize
  a Workspace or trust stored decision flags.
* Compose in `runhost/review.odin` through the existing coordinator,
  store acquisition, recovery, advance and receipt paths. Borrow driver
  callbacks from the CLI. Keep CLI imports out of runhost. Keep files,
  clocks and processes out of the pure decision. No side journal or cache
  may grant work. Limit shared edits to dispatch, codec and replay hooks.
* Borrow plan and grant through joined work. Copy retained frame slices
  before driver reuse. Use bounded values or caller allocator ownership.
  Drain on cancellation, then release slots, wipe grant and prompt copies,
  close lease and store and release plan on every exit. Allocation failure
  before commit leaves the previous head authoritative.

## Verifier contract and pins

The contract is a new durable CLI input. It does not extend `noko-plan-1`.
The closed flowplan field whitelist in `flowplan/schema.odin` stays unchanged
and still rejects unknown keys. Only `review-run --store` accepts the input.
Add one required flag before REVIEW_SUFFIX.

    --verifier-contract PATH

PATH names one regular file read once without following links. Parse it in
`planhost/cli/review_persist_darwin.odin` and `runhost/review_contract.odin`
before any store, lease or child effect. The file is line based with a
version line `noko-review-contract-1`. Each `cmd` line carries one argv
vector as length-prefixed hex tokens. Each `pin` line carries one relative
path inside the scoped tree and its expected SHA-256 hex. Reject unknown
line kinds, duplicates, bad hex, absolute or dot-dot paths, links, trailing
bytes and a missing version. Reject on the first violation with a bounded
cause code.

Fixed bounds are 1 to 16 commands, 1 to 32 argv tokens per command, 4096
bytes per token, 65536 bytes per file and 0 to 64 pins. An empty command
list is rejected as `contract-no-command`. Order is file order and is part
of the digest. The contract digest is SHA-256 over the domain tag
`noko-review-contract-1` and the length-prefixed canonical command and
sorted pin records. It excludes the file path and comments.

Dependency pins are exactly the pin lines of the contract. Admission
re-hashes each pinned file in the tree and rejects a mismatch before launch.
The snapshot digest in invariant 5 includes the contract digest and the
verified pin hashes. No other source of pins exists. Gitlinks are never
read or changed.

Convergence limits are fixed constants and not contract fields. They are
four blocking visits and two consecutive equal rejections. A request cannot
override them. They are stored in the journal at create for audit and
replay checks reject any other stored value.

On `--resume` the CLI reads the contract again and requires the same contract
digest as the journal. Any difference rejects before dispatch with
`contract-digest-mismatch`. A resume without the flag is a usage error.

Required tests cover a missing flag, empty command list, oversized counts,
duplicate or malformed lines, unlisted keys in `noko-plan-1`, a pin hash
mismatch, a digest change on resume and a reordered command list.

## Claim generation

`runstore.Owner.generation` is process local and restarts at one in each
process. It is not used as fencing evidence. The review journal state holds
a durable `claim_generation` as its own field.

* Create commits claim_generation one in the first record.
* Every non terminal reopen commits one claim record that increments it by
  one with overflow checked before the write. This holds when the cursor is
  clean with no active reservations. Existing Recover returns Idle without a
  record in that case, so the review layer in `runstate/review.odin` adds
  its own claim step and does not change Recover.
* Reopen with active reservations commits the claim record first and then
  applies the existing Recover rules at the new generation.
* Every dispatch key, start right and receipt binds the durable generation.
  A completion carrying an older generation is stale and changes nothing.
* The in memory Owner is only the exclusion lock for the live process.
  Replay recomputes the generation from claim records and rejects gaps,
  repeats or decrements.
* Terminal reopen commits no claim record.

Tests kill and reopen at a clean boundary after rejection, repair and fresh
verification. They require generation two on the second process and three on
the third, and a late reply from generation one must change nothing.

## Journal invariants

1. Bind run ID, definition and policy digests to ordered roles, immutable
   verifier contract digest, convergence limits and workspace device and inode.
   Distinguish journal revision from content revision. Record the durable
   claim generation from the claim generation section, key including ticket and attempt, dispatch revision and receipt disposition.
   Persist ownership evidence only. No reusable launch right or grant survives.
2. Reserve charges one scheduler step per role, including repair and Accept.
   Bound total by the lesser of plan and request limits. Retain start, boot
   identity and elapsed deadline across reopen. No refund or reset. Check
   increments before overflow. Only an acknowledged Dispatch mints one start
   right for this acquisition. Consume it before launch. Require current
   owner, slot, lease, grant, clock and cancellation checks at start, after
   join and immediately before publication. Deadline equality expires.
3. Commit receipt consumption, bounded evidence references, projected next
   input reference, gate state, counters, route and terminal decision together
   through prepare and append against the expected head. Swap only on definite
   commit. A duplicate, stale or foreign completion changes nothing. Replay
   validates content sizes and hashes through existing payload storage.
   Never store raw prompts, grants or child logs in journal records.
4. Require strict matching review frames and a bounded versioned durable
   payload within the existing wire limit. Bind it to the dispatch attempt,
   role, content revision and input digest. Reject missing, extra, duplicate
   or contradictory evidence. Pin the nonempty ordered command list from the
   verifier contract file before launch. The trusted local verifier must
   execute it and attest each exact argv, exit and output digest. Require
   complete ordered coverage and all zero exits. Reviewer text cannot supply
   verifier proof.
5. Hash domain-separated length-prefixed bytes with SHA-256. Include the
   sorted relative paths, modes and content hashes of the scoped source tree,
   dependency pins, plan, contract, gate and content revision. Keep store,
   home and logs outside the tree. Reject unreadable or unstable snapshots
   and unsupported links. Bind the verification receipt to this digest and
   the approval to that exact receipt and digest. Recompute before and after
   read-only roles and on reopen. A changed tree invalidates both proofs.
   Stop for fresh verification and explicit approval. Never reinterpret old
   approval against new bytes. Assume a trusted local driver and exclusive
   cooperating workspace writers. This does not attest hostile executables.

## Decisions and recovery

| Joined result | Committed consequence |
| --- | --- |
| Verify passes with complete proof | Advance to Review for this revision only. |
| Review explicitly rejects with blocking findings | Clear verification and approval immediately. Record the visit. Stop at convergence or schedule the bound Repair with the findings. |
| Repair returns Repaired | Increment content revision once. Snapshot the result and require Verify again before Review. |
| Review passes with current proof | Record approval, clear streak and permit only Accept. |
| Accept returns Accepted | Require both current proofs and a live claim. Commit the sink once. Only this commit publishes success. |
| Nonzero exit, malformed reply, missing proof, timeout or cancellation | Retire through the existing failure and stop rules. No approval, synthetic rejection or automatic repair. |

Use a per-gate blocking visit count and previous canonical set. Proposed
defaults are four blocking visits and two consecutive equal rejections.
Require a nonempty bounded set on rejection. Encode each finding as a
length-prefixed tuple of stable rule ID, relative location, severity and
defect ID. Validate fields, sort bytewise and collapse identical tuples.
Compare full canonical bytes across revisions. Persist bytes by reference
and digest. Ignore display order and prose. First or changed set starts
at one. Equal sets increment once per committed rejection. Intervening
repair and verification preserve the streak. A modeled skip consumes a
blocking visit without extending the streak. It exposes no CLI option.
Evaluate cap before repeat after increment. Emit one stop with diagnostics
and a replan request. Never loop on unchanged work or launch unfunded repair.

Reopen under exclusive ownership and validate the complete chain and pinned
inputs. Commit the claim record first and then follow existing Recover rules for
reservations. Resume a clean
cursor with its original budget, findings, proofs and session history.
Never call retry or restart to resume. A dispatched effect without a
trustworthy committed receipt is uncertain even if the child likely exited.
Freeze for reconciliation. Never resend, publish or infer success from
elapsed time. Resolve indeterminate append through store recovery first.
Corrupt or missing evidence fails closed. Terminal reopen is observational.
Publication here means the local accepted sink. Git, remote delivery,
reviewed plan replacement, rerun lineage and workflow generation remain
separate. A replan stop grants no authority to edit or resume a changed plan.

## Acceptance evidence

* Add `verify:review-persist` to `mise.toml` and the test aggregate. Use pinned
  mise tools and fail on missing prerequisites. Preserve every existing gate.
  Run real compiled Noko in debug and `-o:speed` against synthetic local
  children. Record exact role order, PIDs, keys, revisions, charges, exit
  codes and committed receipts independently of CLI summaries.
* Assert Verify, Reject, Repair, Verify, Pass, Accept with six starts and
  one sink. Make rejection text say approved. Check green verification with
  rejection and failed verification with forged approval. Try missing command,
  stale proof, edited file after approval, wrong ticket, expired or revoked
  grant, deadline equality, malformed frame, reviewer exit and timeout.
  Assert no forbidden start or publication. Test exact budget and one short.
* Kill and reap real processes at deterministic barriers before dispatch,
  after committed rejection, after repair, after fresh verification and after
  acceptance. Reopen in another process. Compare with uninterrupted history.
  Kill after a recorded child effect before receipt commit and require
  uncertainty with zero relaunches. Race owners and inject duplicate and late
  replies. Check reordered identical findings across restart, changed sets,
  simultaneous cap and repeat, damaged payload and unsupported CLI goldens.
* Run checked allocator tests in both modes with bad memory fatal. Inject
  allocation and append failures. Check release after cancellation and join.
  Use the package dependency helper and an external consumer to exercise
  public decisions and reject private access. Require runstate to use flowrun
  without runhost, runstore, CLI or Raven. Check store to state and binary
  to host imports. Keep replay dependencies outside production.
* Prove in runnable Lean that publication implies a unique consumed current
  Accept receipt, valid ownership and matching verified and approved revision
  with no uncertainty. Induct over reachable transitions including recovery.
  Check original, remove the revision guard in a scratch copy, require the
  theorem to fail for that reason and check restored proof. No admits or
  new axioms. This proves the abstract decision only.
* Check an independent Quint model with the Rust backend. Record init and
  every operation and input. Include deterministic witnesses for each route,
  skip, ties, equality, owner loss and crash cuts. Replay decoded inputs
  through public production decisions from a separate package. Compare all
  observables at init and each step. Require compiling mutants that retain
  stale proof, reset budget, compare ordered findings, reverse cap priority,
  consume twice, ignore ownership or retry uncertainty to diverge on named
  witnesses. Retain seed and trace. Minimize genuine regressions under tests.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private scratch, HOME, fixtures
and TMPDIR, TMP and TEMP. Clean only that run. Separate binaries, traces
and complete logs under `.raven`. Use no live providers, credentials,
personal workspaces, network, GUI or services.

The verification node runs these once in the foreground and records each
exit status and complete log path. Missing or incomplete logs leave the
gate open.

    git diff --check HEAD
    mise run --jobs 1 verify:review-persist ::: test:review-gate ::: test:runstore ::: test:runhost

The coordinator runs `mise run test` on integrated sources. Keep existing
proof contracts and dependency gitlinks intact. Report any uncovered
consumer or failed check before independent final review.

## Implementation status

Landed in `odin/reviewpersist`, a pure package with no store, host or CLI
imports. It holds the verifier contract parser and digest, canonical finding
sets, bounded convergence with cap priority, and durable claim generation
rules. `verify:review-persist` runs it in both compile modes with bad memory
fatal. These tests are written and have not been run.

Also written and not yet run. `runstate/review.odin` holds the pure durable
review decisions over the flowrun review gate, one scheduler and the
reviewpersist kernels. `runstore/review_codec.odin` holds the tagged review
header, frame and seal with their own magic, canonical re-encode checks,
the bounded evidence payload, an in memory image builder and replay through
`runstate.review_rebuild`. The focused tests are `runstate/review_test.odin`,
`runstore/review_codec_test.odin` and the finding set check in
`reviewpersist/findings.odin`.

Also written and not yet run. `runstore/review_store_darwin.odin` holds the
on disk review journal. It reuses the private run directory, owner lock,
pending file, rename selection, volume barriers and `cleanup_pending` of the
ordinary store, with no side journal. `review_create`, `review_append`,
`review_open`, `review_inspect`, `review_claim`, `review_recover`,
`review_resolve_initial`, `review_resolve` and `classify_run` are the public
operations. Open replays the whole image through `runstate.review_rebuild` and
reads every payload and finding set back by reference. Claim is committed
once per non terminal acquisition before recovery, and a terminal reopen
never claims. The owner carries a separate review cursor. The tests are in
`runstore/review_store_test.odin` and cover real disk create, close, append,
reopen, damaged bytes and references, other roles, ordinary and version
rejection, stale claims, uncertain dispatch and interrupted selection.

Also written and not yet compiled or run. `runhost/review.odin` composes the
durable host as `review_execute` over the review journal. It reuses the
session root, host directory, binding and receipt paths, the clock sample, the
one-use start right and the store owner. It owns no scheduler. A create writes
`source`, `review` and `binding` under the host directory, then the journal. A
resume checks binding, policy, roles, contract digest, workspace identity and a
fresh grant, replays the journal, commits the claim and then recovery, and
never relaunches a dispatched ticket. Role payloads and finding sets are staged
as private blobs before append and read back by reference and hash. The tree
and proof digests and the finding parse come from borrowed `Review_Hooks`.
The driver is a borrowed `Review_Driver` with the same shape as the flowplan
one, so the CLI step adapts it without runhost importing the CLI. A changed tree
commits `Invalidate`, and a missing proof retires through the failure rules.
`runstore.review_inspect_at` and two receipt helpers let receipt repair prove a
strict prefix on a review journal. The tests are in `runhost/review_host_test.odin`
and run on a real store root. They cover acceptance after reject, repair and
fresh verify, a terminal resume, repeat stop, missing proof, cancellation,
duplicate create, missing resume and bad requests.

Still open and not claimed. Compile and run of the new runhost and runstore
code, the `review-run --store` CLI branch with the verifier contract and a
trusted tree, proof and finding parser behind `Review_Hooks`, wrappers from the
planhost review driver to `Review_Driver`, a binding magic that makes ordinary
`resume` refuse a review run by name instead of by journal corruption, the
runhost visibility and dependency checks for the new public names, real process
kill and reopen fixtures, Lean,
Quint with replay and mutants, and the package consumer check. The existing
CLI still rejects `--store`.

## CLI and marker step

Written and not yet compiled or run. This step changes the last sentence above.

* `runhost/types.odin` and `pure.odin` add the binding marker `NOKOHSR1` with
  `build_binding_review`, `binding_is_review` and `decode_binding_review`.
  `decode_binding` still rejects it. Ordinary status, resume, cancel and model
  paths check `binding_is_review` right after the binding read and report
  `review_binding` before any journal read. `review.odin` writes and decodes only
  this marker.
* `Review_Request.definition` is new. A resume with a nonzero value must equal
  the sealed definition digest or it fails with an identity mismatch before
  recovery. The CLI always sets it from the plan file it admitted.
* `runhost/main_darwin.odin` adds `review_native_platform` and
  `review_write_error`.
* `planhost/cli/review_cli_darwin.odin` shares one `review_suffix` parse between
  the legacy route and the durable route. Only a leading `--store` selects the
  durable route. Legacy tails parse as before.
* `planhost/cli/review_persist_darwin.odin` holds `review_persist_main`. Order is
  prefix parse, contract read and parse, one strict plan read and admission,
  review shape check, flowrun compile with each role matched by step ID, lease,
  then `runhost.review_execute`. The platform snapshot returns copies of the
  admitted bytes so the sealed plan is the checked plan. The leased planhost
  driver is adapted to `runhost.Review_Driver` in the CLI. Limit flags on resume
  are usage. A plan that flowrun cannot compile or whose step IDs disagree is
  `invalid_plan`. Flowplan requires root `maxIssues` and allows step `input`,
  and the closed flowrun schema has neither. The CLI therefore hands the host a
  flowrun view of the admitted bytes with exactly those two members removed.
  The host seals that view and resume hashes it, so the sealed plan is the
  plan that was compiled. The flowrun schema is unchanged. Because the view
  drops `maxIssues` and step input, the contract digest handed to the host is
  SHA-256 of `noko-review-bind-1`, the verifier contract digest and the exact
  admitted plan bytes. A resume with a changed limit or input fails with an
  identity mismatch before any role runs.
* `review_trusted_hooks` fails closed. `review_trusted_tree`,
  `review_trusted_proof` and `review_trusted_findings` in
  `review_persist_darwin.odin` are the only names the proof lane replaces with
  the scoped tree digest including the contract pins, the verifier runner and the
  finding parser. No flag or file selects hooks.
* `cmd/noko/main.odin` already routes `review-run` to `review_main`. It needs no
  change.
* Tests are `planhost/cli/review_persist_test.odin` and two cases at the end of
  `runhost/review_host_test.odin`.

Names the next step must cover in package checks. The `planhost-cli` dependency
check in `planhost/check.py` has no forbid for the new imports of `odin/runhost`
and `odin/reviewpersist`, and `odin/runhost` must stay free of `odin/planhost`.
Public runhost names used by the CLI are `Review_Request`, `Review_Hooks`,
`Review_Driver`, `Review_Job`, `Review_Completion`, `Review_Result`, `Report`,
`review_execute`, `review_native_platform`, `review_write_error`,
`root_spelling_ok` and `canonical_run_id`.

## Process acceptance step

Written and not yet run. The host and CLI unit tests pass. This step adds the
process and consumer checks and registers them in `verify:review-persist`.

* The production hooks failed closed in this step and are replaced by the trusted
  hooks step below. `review_persist_native` in
  `review_persist_darwin.odin` is a public entry that takes caller hooks. Only
  `planhost/tests/persist/main.odin` uses it. That private harness supplies a
  flat tree digest, a verifier file and a line finding parser, can trace each
  hook call and can kill itself on the Nth tree call. `odin/cmd` never names it.
* `planhost/tests/review_persist_cli.py BINARY` runs from the root with only
  the production binary and private scratch. It covers usage, contract, plan,
  the closed plan whitelist, legacy help, the fail closed run and the refusal
  of ordinary resume and status by `review_binding` with the effect log intact.
* `planhost/tests/review_persist.py` runs the harness and the production
  binary built with `-o:none` and `-o:speed`. It checks the six start accepting
  route, exact budget and one short, forged and missing proof, child faults,
  edits after proof and approval, timeout and cancel with reaped children,
  reordered repeat, cap and simultaneous cap and repeat, kill and reopen at
  five clean boundaries, three process claim generations 1, 2 and 3, bad
  contract, plan and reordered command resumes, an owner race and an uncertain
  dispatch with zero relaunches. Both modes must agree on bytes and exit codes.
* `planhost/tests/review_persist_deps.py` holds positive and negative
  dependency checks and the public and private name probes for `runhost` and
  `reviewpersist`. `planhost/check.py` and `runhost/check.py` gain the matching
  require and forbid rules.
* Not covered here. A late reply from an older generation and deadline
  equality stay in the host unit tests. A kill after the final commit and
  before output is covered only by the terminal reopen. Lean, Quint replay and
  mutants stay with the later step.

## Trusted hooks step

Written and not yet compiled or run. The three production hooks are real. Their
bodies live in `planhost/cli/review_trusted_darwin.odin`. The names
`review_trusted_tree`, `review_trusted_proof` and `review_trusted_findings`
stay in `review_persist_darwin.odin` as thin wrappers. No flag, file or
environment variable selects them. `review_persist_main` binds their state only
when the hooks it was given are the production ones. Without state they fail
closed.

* Scope is the granted workdir. The walk admits directories and regular files
  only. A link, a special file, a file that changes while it is read, more than
  16384 entries, depth over 24, a file over 32 MiB or a tree over 256 MiB fails
  closed. A root level `.git` is outside the scope and is never read. The store
  root and the home must not lie inside the workdir, or admission stops with
  `scope-overlap`.
* The tree digest hashes a domain tag, the bind digest of the plan and contract,
  the contract digest, every record sorted bytewise by relative path with kind,
  mode, size and content hash, and the verified pins. Admission scans once after
  the lease and before the store. A pin that is not a regular file with the
  pinned hash stops with `pin-mismatch`. An unreadable scope stops with
  `tree-unreadable`. Every hook call scans again and re-checks the pins.
* The proof runs each contract command in file order with no shell. The first
  argv token must be an absolute executable path and no token may hold a NUL.
  The child gets `HOME` from the grant and `PATH=/usr/bin:/bin`, the workdir as
  its current directory, closed stdin and discarded stderr. It runs in its own
  process group with 120 seconds and 16 MiB of output as limits. Cancellation
  is checked before launch and on every poll. Any nonzero exit, loss, overrun or
  unreaped child leaves no proof. The proof digest binds the tree, the contract
  digest and, for every command, its index, exact argv, exit code, output length
  and output SHA-256.
* Findings are lines `finding RULE LOCATION SEVERITY DEFECT` with single spaces
  and severity `low`, `medium`, `high` or `critical`. Other lines are prose and
  are ignored. A line that starts with the keyword and breaks the shape, a
  missing finding and more findings than the buffer all fail. Order and
  duplicates are removed by the existing canonical set.
* Tests are three cases in `planhost/cli/review_persist_test.odin` plus the
  findings case and `planhost/tests/review_persist_prod.py`. The script runs both
  shipped binaries with decoy `NOKO_TEST_*` variables set. It covers the accepting
  route with two verifier runs, terminal reopen with no launch and no verifier
  run, one step short, a failed verifier, a missing and a relative verifier, a
  second verification that fails after repair, pin mismatch, store inside the
  scope, a linked scope, an unparsable finding, a reply without findings, edits
  after a read only role and after approval, reordered equal findings, a changed
  set meeting the cap, a worker kill and a verifier kill with two resumes that
  launch nothing, and an interrupt during the verifier. Both modes must agree.
  It is registered in `verify:review-persist`.

Remaining holes. Nothing has been compiled or run in this step. The shipped
binary has no kill hook, so clean boundary kills with the real hooks are not
covered, only the harness covers them. The verifier time limit and output limit
have no test because no input may change them. A hostile verifier or a writer
that races the scan is out of scope by the trusted local assumption. The scan
uses size and timestamps to detect change during a read. Lean, Quint replay and
mutants stay with the later step.

## Proof and replay step

Written and not yet compiled or run. No shell command ran in this step, so every
file below is unchecked. This step covers the last two bullets of the acceptance
evidence and adds no production code.

* `runstate/proofs/ReviewPersist.lean` is a self contained abstract decision with
  claim generation, a live ticket, verified and approved revisions, one consumed
  accept receipt and a freeze. One inductive `Step` lists every transition
  including claim, recover of an idle, reserved or dispatched ticket, stale and
  duplicate replies, failure, cancel and tree change. `Reach` closes it over
  those steps. `inv_step` keeps one invariant and `reach_inv` inducts over it.
  `publication_sound` gives a unique consumed accept receipt of the current
  generation, matching verified and approved revisions, no uncertainty and a
  frozen state. `single_consumption`, `no_uncertain_publication`,
  `owner_not_ahead` and `publish_inputs` follow. The accept step carries the
  revision guard as two hypotheses. All facts are linear over Nat and are
  closed by `omega`. The file ends with `#print axioms` for every theorem.
* `runstate/review_persist.qnt` is an independent model written from this
  design. It records the input of each action, the status, the effect of a
  decision and thirty observables. It has seventeen named witnesses for each
  route, skip, cap and repeat ties, equal sets, owner loss, crash cuts, budget
  equality and one short, cancel, lost reply, failure, timeout and tree change.
  The random action mixes forward progress with rare stops under the `safe`
  invariant.
* `runstate/review_replay/main.odin` is a separate package. It decodes the
  traces and calls only public `review_create`, `review_prepare`, the reviewpersist
  `canonical_set` and `conv_skip`. It compares the init state, the inputs it sent,
  the status, the effect and every observable on each step and has no test only
  production path. The host never calls a skip, so the replay calls the kernel
  skip on the live state without a record.
* `runstate/tests/review_persist_check.py SCRATCH` is the gate. Stages are
  package boundary, pristine Lean with the axiom audit, a scratch copy whose
  revision guard is removed and must fail inside `inv_step`, the restored Lean
  check, Quint typecheck, seventeen directed traces, two seeded random sets of
  three hundred traces, replay in `-o:none` and `-o:speed`, six trace negative
  controls and seven compiling production mutants in a staged copy. The mutants
  retain a stale proof, reset the budget, compare ordered findings, reverse cap
  priority, keep a consumed ticket, ignore the claim generation and skip the
  uncertain stop. Each must diverge on its named witness and the pristine and
  restored builds must pass it. Production files are never edited.
* `verify:review-persist` now runs this gate after `review_persist_prod.py`,
  which already ran on both shipped binaries.

Remaining defects.

* Nothing here was run. Expect first run repairs in the Lean tactics, the Quint
  syntax and the Odin vet rules.
* The gate reads Lean errors as `File.lean:LINE:COL: error` and axioms as
  `'ReviewPersist.NAME' depends on axioms` or `does not depend on any axioms`.
  A different `raven lean prove` output format leaves the gate open.
* The Lean model is the abstract decision. It does not cover convergence counters
  or finding sets, which only the Quint replay checks.
* Deadline equality, clock loss and stall stay in the host and runstate unit
  tests. The model has no clock input.
* The retry of uncertain mutant makes recover return Invalid and does not launch
  work. It diverges from the model all the same.
* No minimized regression trace is checked in because no divergence was seen.
