# Prompt receipt and host binding

Step 2 of [monitored prompt admission](noko-prompt-retry-admission.md).
Step 1 at `e5b4069` passed its own gates and Neon review only. This contract was
approved before code. Its current check state is under implementation state.

## Compatibility

| Selected journal | Matching host | Allowed behavior |
| --- | --- | --- |
| Run header 1 | Existing nonmonitored bindings under their present rules | Identical bytes, reads, grant checks and resume |
| Run header 2 | NOKOHST4 and monitor v1 | Existing evidence, replacement tag 12 and monitored recovery unchanged |
| Run header 3 | NOKOHST5 and prompt manifest v1 | Both monitored and prompt_retry set, prompt frames only, tags 13 and 14 enabled, 12 forbidden |
| Family, review and other specialized formats | Their existing owners | No new interpretation or conversion |
| Any other combination | None | Refuse before mutation, including a missing or mixed manifest |

Keep legacy `encode_header`, `read_record_body`, `canonical_record_slots` and
`prompt_refusal_test.odin` intact. Use distinct versioned entry points.
Tags 10 and 11 remain reserved. Never infer mode from files, flags on resume
or absent evidence. Step 2 exposes typed storage and host operations to direct
consumers only. No CLI creation, automatic upgrade, worker or retry activation.
Only step 3 may opt in at creation with an explicit prompt limit.

## Selection and canonical bytes

Runstore owns framing and the checked history fold. Use the 144 byte run
header with version 3 and frame width 3136. Keep the ordinary field offsets,
header hash and seal rules, with a hard maximum of 512 revisions including
creation. A prompt frame contains a distinct 14 byte envelope (magic
`NOKOPRC1`, u16 version 1, u16 payload length 3090, two zero bytes),
1042 bytes of canonical record, a 2048 byte receipt and a 32 byte SHA-256
over the previous journal digest and all preceding frame bytes. Require
exact physical size and contiguous revisions through the selected seal.
Use the same private file, device, inode, ownership and bounded IO checks.

Revision 1 anchors the fold at the verified manifest hash. Every subsequent
selected frame owns exactly one inline receipt, including carry and safety
records. This puts the choice between different intents for the same
runstate record inside the journal commitment. No circular hash. The receipt
binds the prior journal digest, previous receipt hash, run identity, revision
and hash of the canonical record. The next link hashes the whole receipt.
Read only the selected journal and exact content-addressed images it names.
Neither pending files, loose receipts, a directory scan nor a newer or older
valid image can supply a missing link. Ignore unselected debris.

Use fixed order, little-endian unsigned fields, u16 schema version, u8
discriminants and strict 0 or 1 flags, u32 limits and counts, u64 IDs,
times, sizes, revisions and attempts, full keys and 32 byte commitments.
Pin offsets and golden bytes in the codec tests. Reject unknown tags,
overflow before narrowing, invalid combinations, nonzero unused slots or
padding, trailing bytes and any decode that fails byte-exact re-encoding.
Distinguish absent from required nonzero fields. Besides the links, encode
the following groups under explicit variants.

* Bind the sample, operation, keys, engine revisions before and after,
  engine head, image size and digest, request commitment, canonical request
  scalars including parent, sequence, auth and outcome, teardown facts,
  decision, effect, launches and charge delta. Carry preserves the exact
  previous image and has no request or debit. Before init the image is absent.
* Bind body, assembled input and exact frame commitments, input revision,
  framed byte count, rejection class, precise stop, start, terminal, join,
  retirement, cleanup and outstanding effect facts where applicable.
* For repair bind R, expected head H, parked revision, parent and successor,
  immutable intent, supplied grant commitment, consent, owner and revocation
  observations, boot and clock validity, cancellation, renewal K or zero,
  effective limit, counters and distinct grant and charge references.

Runhost owns the binding, manifest, private image IO and provenance. Seal
the full `admission_grant_commitment`, route, resolved policy digest with
`final_limit = B`, N, revision bound, L and C in a versioned domain-separated
binding field. Bind boot, definition, run, start, original deadline, stall
and that field in header identity. The fixed manifest repeats the resolved
values and commits the finished header. Rebuild policy including B before
checking its digest. Require the approved single tool-free Claude Code route,
valid grant and canonical inactive fields. Compare each supplied grant with
the sealed original, including effort and child mode. Reject a supplied
mismatch even on safety paths. Grant-free reads and safety confer no issue
right. Keep raw prompts, paths, credentials, grant strings, output and free
text out of new bytes, diagnostics and logs. Existing source and verified
results keep their own rules.

## Joint replay invariant

For every prefix, live preflight and reopen must derive the same runstate,
engine, prompt history and counters. Start from verified source and plan.
Stream actual selected records through runstate replay with verified result
reads. Compare every prepared record including issued and closed slots.
Use the pre-transition scheduler, active keys, head, sample and sealed route
for recovery. Independently reconstruct the expected request from the
transition, prior attempts and committed observations. Compare the complete
observed request and its digest, including engine receipt intent when present.
Run `recovery.init` or `recovery.prepare` on scratch and compare status,
reason, effect, counters and exported bytes. Restore and verify every named
image against identity, engine head, digest, policy and shared header fields.
The image codec omits both mode bits. Verify them separately in the header.
Neither a self-consistent hash nor a head-only restore proves the transition.

| Journal transition | Required pairing |
| --- | --- |
| First agent Reserve | Initialize for the actual issued key at the prior head |
| Initial agent Dispatch | Claim measured input. Above B require Local_Overflow, zero starts and no launch. Equality fits |
| Progress | Match the actual committed start, progress or monitoring decision and sequence. No invented start or automatic nudge |
| Prompt_Reject 13 | Only the sole dispatched root parent, no issue or close. Carry the closed local overflow or pair Complete Refused with one committed start, exact adapter Refused, terminal evidence, exited, joined, retired and cleanup complete or unnecessary |
| Prompt_Retry 14 | Only the last parked parent, no close, one same-ticket successor from runstate. Carry engine unchanged, seal intent and debit one unit atomically |
| Successor Dispatch | Pair Retry against the real Reserved successor and closed parent with the reserved input, references and limit. No second debit |
| Completion and safety | Match actual settlement or explicit host-only transition. A second rejection completes once. Cancel, deadline or Stop can close a parked ticket |

Both prompt events contain only the operation and parent key. Require
zero closed slots and zero unused issued slots. Permit carry only where
the operation and prior state require no engine
change, including unrelated non-agent records. Never silently drop a required
attachment. Reject orphan, omitted, reordered, stale or contradictory pairs.
Require a closed explicit-retry parent with safe effects. Truncation, generic
Provider_Refused, contested receipt, lost start, late result or uncertain
cleanup cannot prove refusal. Never synthesize Stop_Confirmed. Compare
`rs.prompt_view` phase, both keys and revisions after rebuild. A selected
prefix ending before park or dispatch confers no new right.

## One admission and one charge

Require R > 0. For fresh requests H must equal the selected pre-reservation
revision. Run `runprogress.admit_repair` on append and replay
using prefix-derived bounds and the same recorded admission sample.
Require acceptance and the identical charge limit. Recheck nonzero body
and assembly commitments, each different from its parent counterpart,
fresh input revision and strictly smaller positive framed size within B.
Use full commitments even when short IDs match. Freeze the intent over run,
R, H, both keys, rejection, replacement identity and sizes, grant, route,
policy, consent, K and effective limit. Derive independent domain-separated
one-use references from that intent. Reject zero, reused or colliding refs.
Keep operator R separate from the engine request sequence. Bind dispatch
auth to the actual pre-dispatch head, request ID, key, route, input and one
unit. Authenticate before `classify_retry`, reconstructing repeat intent
against the original reservation before checking stale H. Exact repeats
return history only, changed intent conflicts and another ID stays consumed.

* Preserve header and scheduler L. Require positive B within
  `recovery.DEFAULT_FINAL_BYTES` and L ≤ C ≤ `flowrun.MAX_BUDGET`, default C
  to L. Derive U from scheduler use plus prior extra charges without wrap.
  Count the original claim once. If U < L require no renewal and seal L.
  Otherwise require explicit L < K ≤ C and U < K and seal K. Only this
  debit may use K. Never revive Step_Limit, refund or reset on heartbeat.
* Check N and engine capacity independently. Count a reserved retry as
  spent even before engine allowance advances at Dispatch. Use the actual
  parent attempt and checked highest attempt plus one, bounded by
  L + `rs.MAX_REPLACEMENTS`. Require `rs.prepare` on scratch, its three
  free revisions and room under the sealed bound for reservation, dispatch
  and `recovery.SETTLE_RESERVE` further records. Preserve settlement room
  across optional progress. Check engine revision, attempt and request
  capacity separately. Preflight Retry against the scratch reservation.

## Publication and host handoff

Stage and sync binding, manifest and source before selecting creation.
Under owner and expected stamp verify the complete prefix and preflight
the exact successor. Sync immutable image and its directory first. Stage
the frame with inline receipt in pending, sync and revalidate, recheck
owner, stamp and cancellation, rename to journal and complete both existing
barriers before acknowledgement. Promote scratch only on exact success.
Before selection debris is inert. After uncertain selection reopen for
history only. A committed reservation stays spent and blocked after restart.
An uncertain dispatch stays unknown. No failed acknowledgement authorizes IO
to a worker. The separate host status receipt cannot select prompt history.

Expose typed create, paired append and verified reopen operations returning
the selected stamp, both attempts, retry identity, measurements, counters
and blocked or uncertain state by value. Keep codec helpers private.
Borrow records only during callbacks. Allocate bounded replay scratch with
the session allocator, wipe and release on every exit, close owned handles
and expose no partial state on failure. Keep runstore independent of host,
adapter and admission policy. Runhost composes the pure decisions.

* Route `execute_run`, `verify_binding_any`, `progress_mode_ok`,
  `progress_open` and `execute_reopen` through explicit version selection.
  Require full paired verification before status, terminal receipt repair,
  resume, cancel, control mutation or recovery. In `cancel_busy` verify a
  stable committed snapshot including source and images before placing the
  marker, then verify again on acquisition. Directory existence is insufficient.
  Refuse races. Session reads, events, diff, rerun, model, derived and other
  unsupported readers must reject the new version before acting.
* Step 3 must use the same pre/post append boundary in `do_append` and
  recovery, stop `drive` on park and bypass ordinary recovery dispatch on
  reopen. Allow verified safety settlement only. Use `dispatch_one`,
  `mon_dispatch` and `mon_complete` with frozen adapter-measured bytes.
  Recheck ownership, boot, clock, deadline including equality, cancellation,
  revocation, grant and measurement before issue. Only the acknowledging
  process may consume the right once. Preserve agentpolicy issue, reserve
  and spend and adapter authorization. Evidence cannot grant permission.

## Acceptance required after review

Add only `verify:prompt-receipt` and one additive aggregate dependency.
Use pinned tools and isolated runs per AGENTS. Keep generated material in
lane-specific `.raven` directories. Require all lanes to finish.

1. Prove in Lean for all bounded inputs that the executable prefix fold
   accepts exactly the specified link and charge conditions, preserves L,
   consumes at most once and leaves state unchanged on failure. Audit axioms,
   forbid admits and compare boundary vectors to production Odin. IO and
   truthful observations remain native obligations.
2. Model init, both rejections, retry, dispatch, settlement, cancel, cuts,
   duplicate, corruption and reopen in Quint. Report bounds and require
   reachable positive and negative witnesses. Replay decoded inputs from
   an external consumer through production paired storage and host APIs.
   Compare reasons, selected digest, phases, keys, revisions, images, sizes,
   charges, launches and rights initially and after each action. Require
   named divergences for dropped links, swapped requests or parents, stale
   image, missing receipt, bypassed ceiling and duplicate spend mutants.
   Compilation failure is no kill. Keep minimized regressions under tests.
3. Run real checked and optimized native assertions in `tests/prompt_receipt`
   against durable creation, append, close and fresh reopen. Cover both
   histories, exact bounds and exhaustion, same legacy fingerprint with
   changed grant, original format golden bytes and resume equivalence.
   Exercise truncation, extra bytes, invalid slots, rehashed contradictions,
   missing middle or last evidence, orphan files and mixed versions.
   Cut each sync, selection and acknowledgement boundary. Race busy cancel
   and assert no marker, write or issue on invalid history. Sweep allocation
   failures with leaks and bad frees fatal. Scan new bytes and logs with
   synthetic canaries and a seeded leak control. Check public imports and
   private access denial.

Riela owns baseline and scope checks, vet of runstore, runhost and noko,
the new gate and unchanged `verify:prompt-park` and `test:runstore`.
Require final exit and complete log path per check. Independent review
remains open. Steps 3 through 6 remain open for CLI and live dispatch,
exact stop propagation, whole-route replay and mutants, and two-process
native fixtures and leak checks. Keep `verify:prompt-admission` failing
until those steps are complete.

## Implementation state

The code, tests, proof, model, replay and gate task are written.
`verify:prompt-receipt` and independent review are open.

The last gate run passed the package boundaries, the Lean proof with its mutated
control, the Lean and Odin vectors, the private access probes, the selected
runstore and runhost tests and the consumer tests in both builds and the canary
log scan. It then stopped because the Quint model reused the built-in name
`next`. That name is changed. A source reading also found that replay from the
repository root would build its store below the `.raven` link, which the store
refuses, so replay now resolves that directory first. A later reading made the
two shared run prefixes of the model `run` definitions, because `then` is a run
operator. None of these changes has run. The Quint check, the random and directed
replay and the mutants have never run. They were only read over.

The gate forbids a direct `adapter` import in `runstore`. Its link closure
already reaches `adapter` through `flowrun`.

* `odin/runstore/prompt_receipt.odin` and `prompt_store_darwin.odin` hold the
  codec, the checked fold, publication and reopen.
* `odin/runhost/prompt_binding.odin`, `prompt_pair.odin` and
  `prompt_host_darwin.odin` hold the binding, the pairing and the typed host.
  `execute.odin` routes status, resume and both cancel paths.
* `odin/runstore/proofs/PromptReceipt.lean`, `odin/runhost/prompt_receipt.qnt`,
  `prompt_replay`, `prompt_check.py` and `tests/prompt_receipt` check them
  under `verify:prompt-receipt`.

### Downstream API

Step 3 creates a run with `prompt_host_create`, reopens it with
`prompt_host_open`, commits each transition with `prompt_host_step`, repairs
with `prompt_host_repair` and reads `prompt_host_view`. `prompt_measure` sizes
the exact input. Claim and rejection facts are caller observations, so step 3
must derive them from the frozen bytes and the adapter outcome. A committed
launch record is not permission to start a worker.

Step 3 is now [written](noko-prompt-authorized-turns.md) and unverified. It adds
`st.check_prompt_owner` and keeps the codec unchanged.

### Acceptance coverage

Each item is written. Only the parts named above have passed in the gate.

* Creation and append are cut at sync or cancellation, before the rename, after
  the rename, between the directory and volume barriers and at the lost
  acknowledgement. Append also reopens each result under a new owner.
* Busy cancel runs against an owner that extends or damages the history while it
  waits. A separate test moves the selected image during the lock-free walk that
  busy cancel uses. Both refusals on a damaged history leave every file
  unchanged.
* A missing prompt manifest and a monitored manifest beside the binding are
  refused.
* Dispatch and repair appends run with each allocation failing in turn. A blocked
  pending name shows that a failed append keeps the history and can be repeated.
* Receipt offsets and widths are pinned field by field. Header versions 1 to 3,
  the version 1 record body, frame and seal are rebuilt by hand.
* The pinned Lean toolchain evaluates the proved charge rule over 22680 inputs
  and the gate compares that output with the production Odin rule.
* Replay compares the exact repair denial, a change of the selected digest, the
  journal seal, the stored image size and digest and both full keys.
* The reader mutant removes the receipt link check and must fail on
  `tests/prompt_receipt/regressions/link.itf.json` alone. The gate requires that
  trace to equal the one the model produces.
* Session read, events, diff, rerun and the model reader refuse a version 5 run
  and leave every file byte unchanged. The derived hook refuses its binding. The
  planted receipt is well formed around the real binding, and the same hand
  layout around an older binding equals the shared encoder.
* New files, captured logger output, CLI output and gate test logs are scanned
  for canaries. Probes require that listed private names do not compile from
  another package.

### Limitations

* Cuts and allocation faults are injected in one process. They do not show what
  survives power loss.
* Races are forced at chosen callbacks, not explored with concurrent threads or
  processes. Two-process fixtures belong to step 6.
* A source reading finds no allocator request on the append path, so the append
  allocation sweep is expected to end at its first run. It then guards only
  against a later allocation. Rollback is exercised by the blocked pending name.
* The new code emits no log lines, so the log scan only guards against a later
  addition. Private probes cover the listed names only.
* The model predicts when the digest changes and that it matches storage, not its
  value. The vector comparison is bounded to its grid.
* The only rehashed contradiction driven through real storage is the receipt
  link. Other contradictions rest on the pure chain tests.
* Older resume and read behavior rests on the unchanged existing tests.

Steps 3 through 6 of the admission plan remain open.
