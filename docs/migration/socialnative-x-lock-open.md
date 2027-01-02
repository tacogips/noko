# Darwin submission lock on first competing X apply

Design amendment against `4f977642`. Pending independent review by the
shared effects, intentstore and evidence owners. The unrestricted gate
remains open. Keep [the race contract](socialnative-x-race-observations.md),
[execution rules](socialnative-x-execution.md) and
[remaining obligations](socialnative-x-observation-resolution.md#remaining-gates).

**Invariant.** For one approval, at most one live executor can consume
and claim the effect and only that executor may send it. In the healthy
scripted pair require exactly one effect, one matching durable receipt
and one live winner. A second reader can report that receipt. Uncertainty
cannot confer send rights or certify success. Filesystem failure stays
observable even when the other process completes.

## What failed

Keep these as separate immutable observations supplied with this incident.
This source review did not reopen the run artifacts.

| Sample | Disposition |
| --- | --- |
| xshape7.log, retained 0000 event | Fresh unrestricted failure. Role 2 submission openat with O_CREAT returned −1, Darwin ENOENT (2), before flock. Keep the original event and failing verdict. |
| xgate2 | Independent fresh unrestricted failure at the same operation, role and errno. Keep its own evidence and failure. |
| xrace4 | Separate successful actual probe. Report mode failed custody. Ineligible as gate evidence even if the bytes parse. |

Retain all earlier snapshots, including xdiag-safe4 and xdiag-attach1,
their precise historical limitations, both literal header predicates and
the separate wire verdict. Never infer missing events from another run,
repair an old report by chmod, or use a later pass to erase a failure.
Require a fresh report from the bound producer. The independent
`tests/native_completion/social/x_race_report.py` checks a no-follow,
single-link regular file, effective owner, exact 0600, bounded complete
contents, binary digest and exact stage multiplicities. Report mode,
the requested lock creation mode and observed lock metadata are three
different facts.

## Locate the failure

Paths below are relative to `odin/connectors`. In
`soceffects/execute_darwin.odin`, verified Preview and Missing Consumed
lead to submission_lock. A negative fd produces phase-zero Unknown
(`1 Unknown 0 false`) before execute_locked. Verified related Consumed
instead delegates to status. The header alone cannot distinguish a failed
open, unsafe inode, failed flock, real contention or stale Missing.

* `soceffects/journal_darwin.odin` builds a zero-initialized local Leaf.
  Kind 7 and ordinal zero give exactly `social-v1-`, 32 lowercase hex
  intent digits and `-7` (44 bytes before NUL). The caller owns the
  buffer through the synchronous call. No path component, phase suffix,
  action digest or resource prefix belongs here. The audit class check
  only recognizes shape. Independently derive the full name from Preview
  and compare the domain-1 commitments on both lock and open in both
  processes that reach them. Bind each child directory fd to its parent
  pin by device and inode. Numeric fd equality across processes proves
  nothing. A wrong binding fails independently.
* `intentstore/files_darwin.odin:lock_private` first validates the
  effective-owner 0700 directory and absence of extended ACL. It then
  calls openat once with RDWR, CREAT, NOFOLLOW, NONBLOCK, CLOEXEC
  (0x01000306), mode 0600. In `race_files_darwin.odin` the audit wrapper
  saves errno immediately after the call, records raw result and restores
  errno after bookkeeping. The ordinary path uses the native call.
  Check the paired code 8 end under code 5 class 1, descriptor ID zero
  on failure. ENOENT on a null ACL lookup is expected at a different
  site. ENOENT on a Consumed read means Missing. Neither explains away
  an actual negative open return. Ignore residual errno on success.
* No lock fd exists on this branch. There can be no corresponding file
  stat, ACL, flock or close. Wrong mode, umask effects on a created
  inode, link count, size or ACL refusal require separate evidence.
  `tests/socialnative/x/race_oracle_files.py:locks` correctly yields
  `lock-open-io`. `race_oracle.py:_unused` must keep rejecting it.
  The existing both-role synthetic ENOENT negatives test interpretation.
  They do not exercise the kernel.

Concurrent first creation on a previously absent persistent name is a
plausible trigger. The two returns establish an OS interface failure.
They do not identify a kernel defect, filesystem implementation, creator,
or linearization point. Check actual flags and mode at the native boundary,
stable leaf storage, directory lifetime, initial absence, overlapping call
intervals, other actors and final inode before attributing a collision.
A later good inode cannot prove what a failed lookup saw. Exclude descriptor
reuse, directory replacement and unlink independently. If the bindings
disagree, investigate that discrepancy first.

## Smallest candidate for shared review

Investigate **exclusive create followed only on EEXIST by one existing-file
open**. This makes creation distinguishable from lookup without treating
ENOENT as permission to continue. Require the native comparison below and
formal review before adoption. There is no evidence yet that Darwin will
avoid the failure with these flags.

Limit the change to the submission primitive used by
`soceffects.submission_lock`. Let intentstore own a narrow entry point
sharing the existing directory, regular-file, flock and cleanup code.
Select it explicitly by operation, never by parsing names, family, audit
flag or caller PID. Review all submission callers including prior approval,
inspection, processing, review and reconcile. Leave resource, cache,
broker and other lock_private users, journal reads and create_once intact.

1. With the same validated borrowed directory and immutable leaf, add
   EXCL to the original open (0x01000b06, 0600). A successful fd proceeds
   directly to validation. Capture failure errno immediately. Only
   −1/EEXIST (17) permits exactly one open on that same dirfd and leaf
   with RDWR, NOFOLLOW, NONBLOCK, CLOEXEC (0x01000106, no mode argument).
   Every other failure and every failed second open end acquisition.
2. EEXIST proves neither identity nor ownership. Keep the persistent
   never-unlinked namespace and private-directory trust premise explicit.
   Require fstat on the actual fd, effective uid, one link, zero bytes,
   exact regular 0100600 and no extended ACL. Never chmod, truncate,
   replace, unlink or recreate a suspect lock. A vanished name fails
   closed. A same-uid writer replacing a valid inode could split flock
   ownership even after a path recheck. If stable custody cannot be
   established, stop this proposal for a separate namespace design.
3. Attempt exclusive nonblocking flock (6) once. Either opener may win.
   On validation or acquisition failure close any owned fd once and
   surface cleanup failure as uncertainty. Only −1/EWOULDBLOCK (35)
   with clean close and proved opposing hold qualifies as Busy. Preserve
   the existing public Unknown mapping. On success transfer one owned
   fd, keep it through the existing locked work and check release before
   returning. No inherited lock or nested send authority.
4. Preserve files_ready, locked freshness, cuts, exclusive durable
   Consumed, authorization, resource-locked Action, phase Claim and all
   send and publication checks. A delayed acquirer can still lose
   Consumed creation with EEXIST and return U0. That EEXIST is a
   different operation. A crash can leave an empty lock or partial
   record. Reopening the former never repairs or authorizes the latter.

Do not retry CREAT on ENOENT, loop on errors, sleep, wait for a winner,
probe existence then create, retry apply or reinterpret IO as Busy.
Those approaches can mask custody loss, race a replacement or change the
observed approval and clock. No precreation in preview or harness, global
mutex, extra admission lock, or serialization of the unrestricted pair.
If exclusive creation still fails, retain the failure and leave the gate open.

## Exact evidence for a changed open sequence

Freeze the [v1 ABI](../../tests/socialnative/x/race_events.md) and old
decoder tests. The current single-open helper
(`race_oracle_files.py:FileAudit.open`) requires exactly one code 8. A new protocol
needs a separately reviewed, explicitly version-bound grammar for the
new binary before use. Never auto-detect by accepting whichever parse
passes. Preserve slots, bounds, seals, nonce, role, invocation, binary,
pin, tickets, commitments and exact consumption of every operation.
Budget the extra begin/end pair within existing limits. Keep the generic
single-open rule everywhere else.

Under class 1 only, consume one validated directory scope then exactly
one exclusive open, plus exactly one ordered existing open iff the first
returned −1/17. Match both operands, masks and mode scalars (zero for
the second). Record both raw results and immediate errors. Failed opens
own no lifetime. Only the successful open ID owns the regular checks,
flock and sole close, including release outside scope. Keep first failure
and final cause distinct. Reject extras, skipped checks, contradictory
results, wrong parents, foreign lifetimes and unconsumed events.
Keep typed file access, business branch, causal graph and prediction
before terminals. No new clean IO row or relaxed report checker.

For an initially absent submission leaf require one exclusive creation
in a healthy pair, even if only one process enters. Place it causally
before any competing EEXIST lookup within syscall intervals. Bind all
successful opens to the same independently inspected final device/inode.
For preexisting controls require the initial pin and preserved inventory.
Order Busy strictly inside the opposing hold, stale acquisition after
release, and reject cycles or ambiguous explanations. Never order
overlapping operations by end tickets or equate creator with sender.
Mutate each edge, errno, flag, mode, name, role, lifetime and inode,
drop or duplicate either open, invent fallback after ENOENT, substitute
lock EEXIST for Consumed EEXIST and forge Busy. Require rejection.

## Direct Darwin regression and acceptance

Add a separate native test of the real submission primitive in ordinary
and audited builds. Use fresh private synthetic directories and independent
processes with separate opens, no inherited lock fd. Compare baseline and
candidate on the same filesystem, toolchain and predetermined trial budget.
Retain every trial, including nonreproductions. Record platform, binary
digests, pins, initial and final inventories, raw syscall evidence and
exits. A clean finite sample alone cannot establish the cause.

* Start two children against one absent canonical leaf. For this isolated
  test only, release both ready children together. Each calls the real
  primitive once and reports its actual fd success or refusal over a
  separate bounded channel. Hold any successful fd until both outcomes
  arrive. Require exactly one holder and one proven Busy. Independently
  open the inspected inode without create in the parent, verify a real
  conflicting nonblocking flock while held, then acquire after checked
  release and reap. Check unchanged inode and bytes. Compare child
  outcomes and parent observations against the audited syscall ledger.
  An undifferentiated −1 cannot prove Busy in an ordinary build. Require
  audited proof separately. A timeout, missing child or close failure
  fails the trial. Release and reap on every path.
* Separately force a known holder in each role and verify the contender's
  real flock error, clean close, no protected work and later reacquisition.
  Exercise initial creation, existing safe lock and creator delayed before
  flock. In isolated refusal cases use a real symlink to a protected
  sentinel, unsafe mode, nonempty and multiply linked files and invalid
  directory. Check the actual first failed operation, no subsequent
  flock on failed validation, no changes to targets and no effect.
  For a scheduled disappearance control remove only a disposable unheld
  fixture after EEXIST before lookup. Require ENOENT and no recreation.
  Keep historical first-open errors as negative evidence, never inject
  a syscall result to claim live coverage.
* Independently retain the original unrestricted create_post journey,
  both futures in submission order and all existing inputs and deadlines.
  No barriers there. Require one authorized POST /2/tweets with exactly
  `{"text":"Hi"}`, one peer acceptance, one live selection, no extra
  traffic and the authenticated Preview → Consumed → Action and Claim 1
  → Complete Receipt 1 inventory (Action and Claim both parent Consumed).
  Check unrelated leaves, absence of Resolution and successors, and
  traffic-free +301 status and identical apply with receipt only.
  Keep both orientations of every scheduled pair, Before_Consume Busy,
  nested +299 Unknown, all six fault cases, exact raw frames, historical
  outcomes, typed oracle, settlement, report custody and mutation controls.
  A failed unrestricted sample blocks even if every isolated test passes.

## Prerequisites and ownership

Before production edits require independent shared-owner review and the
additive two-owner plus synchronous nesting Quint work specified in
[observation resolution](socialnative-x-observation-resolution.md#same-approval-in-two-processes).
Model absent, persistent and unsafe names, exclusive creation, EEXIST
lookup gap, disappearance, open errors, verified inode, flock, ownership,
release failure and restart. Include both reads, clocks, authority, lock
order, claims, send, publication and sync cuts. Prove mutual exclusion
under explicit custody, no stale consume, duplicate, nested or denied
send, false completion or host success from family evidence. Require
reachable reversed creator/holder, Busy, refusal, nested Unknown,
settled Complete and crash witnesses. Refute early release, IO-as-Busy,
fallback on arbitrary error, split ownership, duplicate send and false
certainty. Simulate and model check before Odin, then replay against
the native consumer before acceptance. No change to exact calculations
or existing Lean obligations. A model cannot prove Darwin errno behavior.

Coordinator owns all execution, evidence keys, safety, package and importer
checks, sanitizer runs, native replay and final integration. Preserve all
bounds, proofs, historical controls and independent gates including
Instagram and PS-X1–5. Require checked revision, complete foreground log
paths and terminal exits. This amendment records no implementation,
verification or acceptance.
