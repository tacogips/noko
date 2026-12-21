# R2-F2 confirmed session comparison

First design. Implementation waits for explicit approval from read-only design review.

## Surface and ownership

Accept only `noko session diff LEFT RIGHT --store ROOT [--output json]`.
Use status rules for canonical nonzero IDs and root spelling. Parse before IO.
Return 2 for usage, 0 for any confirmed comparison and 1 for all other failures.
Keep status syntax, bytes, exits and lock behavior unchanged.

Keep the Darwin reader and CLI renderer in separate new files in `odin/runhost`.
Expose a headless `session_diff(root, left, right, allocator)` returning an owned
redacted report and a reason. Borrow arguments only during the call. Provide
one release operation that frees through the supplied allocator and zeros the
owner. Check all sizes and allocations. On failure return a zero owner.
Close every descriptor and discard scratch on every exit. Keep callbacks,
pins and evidence private. No observer pointer survives its callback.

Put the deterministic record fold, pair decision and ordered comparison in
`odin/sessiondiff`. It consumes runstate values without filesystem, runhost,
CLI, provider or UI imports. Both the external replay driver and runhost use
these production decisions. Keep runstore and runstate unchanged. Limit existing
file edits to shared reader extraction, dispatch, discovery and gate wiring.
No history, result export, rerun, GraphQL, dependency or format changes.

## One confirmed interval

Success requires both final views to have coexisted under the same clean
store boundary. Two independent successful status calls cannot establish this.

1. Walk and pin one private local root. Open its existing `owner.lock` read-only
   with no follow, nonblocking and close on exec. Require the runstore lock
   policy including owner, device, mode, ACL, regular type, single link, zero
   size and matching named inode. Take shared nonblocking flock once. Reject
   contention, missing lock or unsupported locking. Recheck path and bindings.
   Never call writer acquire, create, repair, clean, sync or take a write handle.
2. Hold that description across both inputs and publication validation.
   Production journal and receipt writers require exclusive flock on this
   permanent inode. A writer already holding it excludes the read. A later
   writer cannot publish inside the interval. This relies on the reviewed
   private local store and cooperating writers. Advisory locks cannot prove
   absence of arbitrary same-user edits restored between observations.
3. Pin both run and host directories and their journal, binding and receipt
   files before collecting either view. Validate private named identities,
   sizes and file types. Require absent journal `pending` and no receipt staging
   entries matching the publisher's `t-` names. Fail on inspection errors.
   Deduplicate equal IDs only. Reject aliases across distinct inputs.
4. Share the checks in `session_read` and `session_read_final_check`. Decode
   exact binding and receipt bytes, match embedded binding and requested IDs,
   recompute policy and require the exact bound header. Use `runstore.committed`
   with durability off, pinned final checks and a private observer. Require
   successful full sealed stream validation and exact summary identity,
   revision, chain and complete terminal equality with the receipt. Treat all
   observed records as provisional until success. Reject any fold error.
5. Build the whole candidate privately. For CLI use the same internal operation
   with rendering into checked memory before the final fence. Reconfirm both
   selected streams and compare their full stamps and projections to the
   first pass. Recheck both sets of original pins against names, host bytes,
   clean staging, metadata, root path and lock identity after the second read.
   Reject even byte-identical inode substitution. Never refresh just one side.
   Only then commit the immutable report for return or output. Release the
   lock before potentially blocking stdout. The report describes that common
   instant and makes no freshness promise after release.

## Meaning of equality

Compare final observable structure. The chain authenticates each selection
within the store contract. It never decides equality across sessions.
Keep IDs and revisions as labeled context. Exclude them, boot UUID, start
time, progress clocks and chain bytes from equality. Compare definition
digest and policy inputs separately. Policy means binding kind, grant or
manifest fingerprint, limit, deadline duration and stall duration. Validate
the full stored policy digest even when only boot or start differs.

Fold the revision-one header and each committed record in order. Track issued
tickets by serial within each side. Apply dispatch, recovery replacement,
and every closure including sibling closures on stop. Preserve the latest
attempt number and issuance count per ticket. Validate identity, contiguous
revisions, bounds, attempt progression, live key and phase, closure disposition,
failure and output reference shape. Reject duplicate or impossible transitions,
orphan closures and terminal summaries inconsistent with the fold. Check
terminal cause, used count, highest attempt, decisive and uncertain keys
and sink reference. Normalize keys by removing run identity and mapping to
aligned tickets. Compare references by presence, size and digest internally.
This checks recorded metadata. It cannot reconstruct unissued steps, execute
the plan or verify payload contents from a journal alone.

For equal definitions align by numeric step, wave, item and occurrence
within that tuple in issuance order. Merge the sorted union. Include every
one-sided row as added on the right or removed on the left. Compare reserved,
dispatched or closed disposition, failure, attempts and result reference.
For different definitions mark incompatible and different. Emit each side's
ordered rows separately with no inferred correspondence.

Both formats carry left and right ID, revision, terminal cause and row count,
definition, policy and terminal change flags, compatibility, equality and
exact added, removed, changed and unchanged counts for compatible inputs.
Use null alignment counts for incompatible inputs. Include all unequal rows
with numeric coordinates, side states, attempt values and result change flag.
Use decimal strings for u64 JSON values. Use fixed field order and static
labels. Never print hashes, source, step text, paths, credentials, payloads
or untrusted diagnostics. No truncation or fixed preview limit.

Equal holds exactly when all compared run fields agree and every aligned
row agrees. Self comparison still requires confirmation. Swapping operands
preserves equality and order by key, exchanges sides and swaps added with
removed. Invalid evidence yields neither equal nor different. Emit only a
fixed stderr error and empty stdout on any prepublication failure. Ignore
SIGPIPE and check all writes. Report write failure without a second report.
A failing sink can retain bytes already accepted.

## Acceptance and handoff

* Prove in runnable Lean that the ordered merge on strictly sorted unique
  keys emits exactly the unequal union entries and has zero differences
  iff the maps agree. Lift to run flags and prove invalid pairs cannot
  classify. Check without admissions or new axioms. This theorem assumes
  validated projections and does not prove Darwin IO or Odin equivalence.
* Model lock, pins, observations, writer attempts, final fence and publication
  independently in Quint. Assert common validity, no output on rejection,
  self equality and reversal. Require deterministic witnesses for contention,
  clean success, same semantic data with distinct chains, changed result,
  incompatible definitions, stale side, replacement and mixed generations.
  Replay initial state and every action from inputs through production Odin
  decisions. Compare all observables including rows and counts. Require
  targeted mutants dropping a final check, accepting mixed heads, comparing
  chains alone, ignoring result changes or reversing sides to fail at the
  intended assertion. Retain seed and minimized regression traces under tests.
* Exercise an external public consumer, private visibility and transitive
  import checks with the pinned package helper. Check allocator failure at
  each acquisition, release after input disposal, repeated failures and
  descriptor leaks. Cross-check the fold against real runstate transitions
  and committed replay using synthetic plans and known results.
* Drive real debug and `-o:speed` binaries in both formats. Use production
  fixture writers. Assert exact output for self, distinct identical runs,
  progress only, policy only, incompatible plans, live and terminal heads,
  recovery, fanout, sibling closure, same-size changed output, both orders
  and maximum rows. Scan both streams for sentinel leaks. Check malformed
  argv, missing files, unsafe links, dirty staging, torn seals, swapped
  bindings, stale receipts, malformed records and terminal mismatch.
  Force closed pipe and failed output. Compare store names, identities,
  modes, sizes, modification times and bytes before and after reader calls.
* Use deterministic process barriers around collection and final validation.
  Hold a real exclusive writer, attempt publication between sides, then
  publish after release. Require busy rejection or one whole confirmed pair.
  Inject same-size mutation and identical replacement on either side after
  capture, including left while right finishes. Require empty stdout and
  failure. Account separately for deliberate fixture writes.
* Append `Session_Diff` after all existing operator IDs including
  `Serve_Runtime` at 70. Preserve discovery order, workflow serve,
  `workflow run --usage` and status regressions. Add `verify:session-diff`
  to `mise.toml` and the test aggregate with all checks above. Keep discovery
  independent. Fail closed on missing pinned tools or fixtures.
* Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
  Use `mktemp -d "$root/run.XXXXXXXX"` for private synthetic home, fixtures
  and TMPDIR, TMP and TEMP. Separate build and trace directories under
  `.raven`. Clean only owned scratch. No live providers, real secrets,
  user workspaces, interactive UI or external services. Keep any loopback
  discovery fixtures isolated and synthetic.
* After approval and implementation the verification node runs
  `git diff --check HEAD` and
  `mise run --jobs 1 verify:session-diff ::: verify:discovery` once in
  foreground. Record each final exit status and complete log path. Missing
  or incomplete evidence leaves the gate open. The coordinator runs
  `mise run test` on integration. Preserve independent final review.
