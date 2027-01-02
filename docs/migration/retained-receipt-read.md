# Inspect one retained emit receipt

Design for independent review at `d3d27e5a873506388fee37f45a2c9943a89260d1`. Scope is E1 in
`parity-cli.md:113–116` under the explicit read authority in
`noko-event-and-reply-history.md:9–32`. E2 redispatch remains separate.
No previous design or review report was present.

## Parent evidence and diagnosis

On the clean parent, with ODIN_CHECK_RELEASE unset, I ran

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/retained-receipt-read-parent.json build:noko-check
```

Build and runner exited 0. Complete log `.raven/checks.itln7zr4/builds.log`
under this checkout's Raven root. This built the executable only, with zero
acceptance tasks. The linker warned about the duplicate pinned SQLite archive.
The foreground `mise exec -- python -B -` process probe exited 0 and recorded
all child arguments, exits and both streams in
`.raven/completion/retained-receipt-read-parent-probe.log`.

In private scratch, initialize and import a literal local-demo workflow, emit
hook event e1 under rule r1, then reopen in separate processes. Init, import
and emit exited 0. Emit returned a dispatched receipt
`evt-1896e973af216dd033b47a95f9fdb978` with `agent_access:"none"`.
Append 1,001 valid records with different receipt and event IDs. Ordinary
`events list --local-root BASE --output json --limit 1` returned other1000
(exit 0). Add `--receipt-id ID` **in place of** the limit. The real ID,
an absent ID and the real ID after appending an incomplete final object all
gave exit 2, empty stdout and `unknown option --receipt-id`. Ordinary list
after that append exited 1 with the invalid-record diagnostic and empty stdout.

These are manifestations of one missing product operation. Existing checks are
correct for their contracts. No expectation changes.

* `odin/cmd/noko/events_history_darwin.odin:19–54,66–159,199–221`
  has no ID option or dispatch. All three probes stop at lines 116–118 before
  storage. Add the list-only grammar below and route it to a dedicated public
  read. The same three probes must give one row, not-found and invalid-record
  respectively.
* `odin/eventhistory/list_darwin.odin:19–52,97–103,145–164` filters only
  status and evicts by limit. Even 1,000 rows cannot contain the target above.
  `tests/events_emit_serve/check.py:195–215` checks the newest row only.
  Match inside the scan before any eviction. Keep the existing late-error
  barrier. Exercise both directions of window loss and a correction after a gap.
* `odin/eventhistory/record.odin:8–13,38–62,65–89` intentionally projects
  known list fields. It drops attribution and has no inspection marker.
  Extend only the exact projection. Test against the persisted emitted object,
  an attributed dispatch and its failed correction. Preserve ordinary duplicate
  rows including the different identities in `tests/event_reply_reads/check.py:185–187`.

## Command and authority

Use `noko events list --local-root BASE --receipt-id ID [--read-only] [--output json]`.
Read-only is inherent. Document this form in list help. Pass the verb to
history_parse, recognize the new value option only for list and use the existing
seen bit and attached/separate scanner. Leave replies' unknown-option behavior
and help intact. Require a nonempty valid UTF-8 value, compared literally without
trimming, case folding, JSON parsing of argv, prefix matching or regenerating
the ID. Use attached syntax for a leading dash. Reject invalid ID at both
boundaries. Preserve existing leaf help and ordinary parsing. For an executing
exact request allow only one root, one receipt ID, optional output in any
existing format and optional single bare read-only. Track bare switches so
dry-run and repeated read-only cannot disappear. Reject explicit limit (even 1),
status, scope, file, event-file, mock-scenario, runtime-environment-channel,
other selectors, extra positionals, missing or duplicate values and roots
before IO with usage exit 2 and empty stdout. Keep current scanner diagnostics,
use `invalid receipt id` and `invalid event command arguments` for new value
and combination failures. No fallback to a different root or operation.

Return a singleton through history_render unchanged. JSON uses
`{"events":[ROW]}`, JSONL one ROW, default/text/table a one-element array,
each with LF and compact sorted keys. ROW contains optional agent_access,
envelope (event_id, occurred_at, payload, source_id), event_id, outcome
(kind and session_id or reason), original receipt_id, **replayed false**, rule_id.
No duplicate indicator, new ID, grant, reply routing, persona or arbitrary extra
struct fields. Payload remains data. Use the selected row alone for attribution.
An absent field stays absent. For exact reads validate optional top-level
agent_access on every row as a single string from none, read-only,
workspace-write, danger-full-access per `odin/eventsserve/agents.odin:32–62`
and `event.odin:344–349`. Reject invalid, duplicate or mistyped attribution.
Ignore any stored replayed value and emit the constant boolean.

Exit 0 only on complete output. In `odin/eventhistory/types.odin` add distinct
Bad_Id, Receipt_Not_Found (`receipt not found`) and Receipt_Conflict
(`conflicting receipt identities`) errors with constant messages. Confirmed
absent events directory or log under an admitted base, empty log and clean
stable EOF without a match give Receipt_Not_Found. Preserve base admission,
unsafe, busy, changed, too-large, invalid-record, IO and resource failures.
All read failures exit 1 with bounded stderr, no input echo and empty stdout.
Stage the whole response before the existing checked write. A broken sink
can fail after accepting bytes.

## Selection invariant and implementation

For requested decoded ID q let M be the subsequence of matching admitted
records in physical order. Each match must have consistent outer and envelope
event IDs. Its identity is the decoded tuple (envelope.source_id, event_id,
rule_id). Refuse inconsistency or two different tuples for q. Only q is
subject to cross-row identity comparison. Outcome, access, time and payload
are not keys. For one identity return the **entire last matching row**, even
if its time is older. No field merges. Rust a5e62e1
`crates/services/noko-events/src/replay.rs:13–20` supplies the full read,
exact equality, absence and inert return, but its first match predates the
Odin correction rule. See `odin/eventsserve/event.odin:177–179,200–212,249–251`
and `odin/cmd/noko/events_receipts_darwin.odin:510–513,589–605`. Taking the
first could report dispatch after a recorded failure.

After each valid prefix the private candidate is empty iff M is empty,
otherwise it equals last(M) with its original identity. A nonmatch leaves it
alone. Conflict or any failure is terminal with zero public rows. No prefix
is visible. Publication requires completed validation, unchanged source,
no error and one candidate. Missing is decided only after the same checks
for an existing log. An invalid trailing row therefore defeats both a hit
and a miss. Stop on first fatal error, never on first success.

1. In `odin/eventhistory/policy/policy.odin` add an import-free exact decision
   over wanted and current IDs, current key, envelope event and optional prior
   key. Return a fail-closed enum (zero invalid, ignore, retain, conflict).
   Use fieldwise string equality. Add a finish decision using publishable
   plus candidate presence to distinguish refusal, miss and release. Exercise
   the decisions in `policy/policy_test.odin`. No new package or provider imports.
2. In `list_darwin.odin` retain list's signature and introduce
   `lookup(root, id, allocator := context.allocator) -> (Snapshot, Error)`.
   Both call one private reader with explicit mode. Lookup uses capacity one,
   never a caller limit. Reuse dirs_open, open_leaf, shared lock, private
   descriptor checks, 64 MiB stat and streaming cap, EOF size check, final
   unterminated line handling, before_publish, descriptor/name and directory
   revalidation at lines 104–153. Map only the two confirmed absence branches
   to exact miss. Keep scan error before changed before miss. No writer,
   initialization, config, workflow evaluation, session access or ledger path.
3. In keep, call doc_parse and admit_receipt before selection on every nonempty
   segment. Extend `record.odin` with exact-only attribution admission and
   conditional sorted rendering using the same typed renderer. Use node_string
   (`json.odin:395–397`) for decoded IDs and keys. Apply the policy before
   rendering or window_push. Leave ordinary status filtering untouched.
   Borrow argv through return and Doc views only through this keep call.
   On the first match copy the three key strings into one checked, exactly
   sized allocator-owned buffer with explicit field slices, bounded by the
   decoded text length. Keep a separate presence bit. Release the backing
   allocation once in scan cleanup. Never retain a Doc index or scratch slice.
4. Reuse the one-slot ring and MAX_RETAINED_BYTES. Check sizes before addition,
   every allocation, append count and render result. On replacement release
   and clear the old slot before allocating its exact-size successor, abort
   on failure without exposing the old row. Clean all partial owners, locks
   and descriptors on every exit. Allocate the result rows only after the
   barrier, move once, clear the slot and destroy with the original allocator.
   Return a zero snapshot on every error. No cleanup of named results by defer.
   Keep existing imports and private helpers, apart from core:unicode/utf8
   for ID validation in the reader. Do not add host-to-writer dependencies.

## Evidence to add

* In `tests/event_reply_reads/check.py` add receipt_read_reopen using the
  real executable in each selected mode. Recreate the offline catalog fixture
  from `tests/events_emit_serve/check.py:139–215` locally without importing
  its executing harness. Compare the single committed line against emit minus
  duplicate, then derive expected inspection bytes independently from that
  line plus replayed=false. Use 1,001 newer same-status rows, verify ordinary
  limit 1000 excludes the target, then reopen twice from a different empty
  private HOME and cwd without catalog settings. Poison the synthetic config
  after emit. Compare exact streams and exits for all formats and both option
  spellings. Snapshot names, modes and file bytes under both homes, base,
  project, store and sibling before and after each read. Explicitly compare
  session/run inventories and dispatched receipt counts (delta zero) and
  original session_id. Local literal sessions are process-local per
  `events_dispatch_darwin.odin:259–265`. Also assert no new session tree,
  unchanged receipt bytes and no extra files. Use a sibling with the target
  absent and then a different same-ID row to prove root isolation.
* Cover every grammar exclusion above with inaccessible storage, escaped
  Unicode and quote IDs, case/prefix decoys, target beyond the first 1,000,
  nonadjacent correction, each tuple component changed, inconsistent envelope
  event, malformed attribution and unknown fields. Repeat hit and miss with
  corrupt final nonmatch, missing directory/leaf, empty log, held exclusive
  lock, unsafe link and cap at and over 64 MiB. Assert exact diagnostics,
  no sentinel leakage and no creation. Preserve all original fixtures.
* Extend `odin/eventhistory/eventhistory_darwin_test.odin:60–155` with the
  existing deterministic swap hook after hit and miss, same-file growth,
  allocation failure at every index through successful large-row correction
  and snapshot transfer, zero rows on each failure, repeat destruction and
  successful retry. Include decoder reuse and key lifetime across growth.
  In `odin/eventhistory/check.py` include lookup in the public probe, retain
  private probes and dependency checks, vet changed packages with odin check
  and nil-deref, uninitialized and atomic-access vets. Keep fatal bad-memory
  tests and checked modes. Exercise new manual ownership under separate address
  and thread sanitizer unit runs with the guide's Darwin ASan test support
  in `odin/eventhistory/asan_darwin_test.odin` if needed, gated to ASan.
* Extend `odin/eventhistory/proofs/EventHistory.lean` from window_selects
  at line 58 with decoded ID equality and cap one. Prove by prefix induction
  that the checked fold rejects exactly inconsistent/conflicting matches on
  valid input and otherwise agrees with reverse-filter-take-one. Prove miss
  iff no match on stable valid input and no release on incomplete, failed,
  conflicting or changed input. Retain all existing proofs. This proves the
  abstract selection and release rule. Native tests cover decoding and IO.
* Extend `odin/eventhistory/model.qnt`, `replay/main.odin`, `replay/decide.odin`
  and the check.py named and mutant inventories together. Add exact requests,
  requested ID, distinct physical row tokens, decoded IDs, identity components
  and correction outcomes. Record inputs in post-state. Keep bounded traces
  within replay CAP. Derive safe independently from the matching subsequence,
  with empty visibility before publish and on refusal. Include missing,
  older hit behind nonmatches, later hit, correction, conflict, late invalid
  and replacement witnesses in named runs and randomized steps. Decode and
  validate the extended schema, replay inputs through the same production
  policy and compare candidate token, cursor, phase, error, stability and
  visible result from init through reset. Never derive actuals from expectations.
* Follow the existing EVENTHISTORY_MUTANT pattern in replay/decide.odin.
  At the call to the production selector, **first_window** discards rows
  after cursor one before matching. On [other, target] require a window
  mismatch at scan two. At the production release decision,
  **partial_publication** falsely supplies completion on a scanning step.
  On [target, malformed] require a vis mismatch at scan one. The clean
  driver passes actual completion and stability and publishes only on the
  publish action. Keep mutation switches out of the shipping command.
  Require each mutant build to exit 0 and its specific replay to exit 1.
  A build error or unrelated rejection is insufficient. Keep all old
  controls, seed 12345, simulations and clean replay before and after.
  Retain minimized divergent witnesses under `tests/event_reply_reads/`
  and replay them against clean and mutant binaries. Keep generated ITF,
  binaries and complete stage logs under .raven.

## Verification sequence

Independent design review precedes edits. Use inherited internal build roots,
resolve `root=$(mise exec -- python -B scripts/odin_paths.py)` before changing
HOME, make a private `mktemp -d "$root/run.XXXXXXXX"` per probe, set TMPDIR,
TMP and TEMP there and clean only that run. Give every product process private
HOME. No live services, credentials, UI, release mode or global changes.
Use the parent probe above as the negative discriminator. Repeat its three
cases on the candidate via the new process fixture. For any necessary focused
iteration use a fresh report suffix, one runner at a time. On the sealed
candidate run once in verify with ODIN_CHECK_RELEASE unset:

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/retained-receipt-read-verify.json verify:event-reply-reads verify:events-emit-serve verify:event-delivery verify:safety verify:packages
```

Record the exact commit, final runner, build, proof, test, replay and control
exits and complete log paths. Incomplete evidence stays open. Independent
implementation review must cover that same checked commit. Integration owns
the full suite. No shared tasks, vendor, ledger or findings index changes.
