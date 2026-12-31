# X submission lock trace mapping

This model covers one sealed standalone X create_post approval with no
files, one logical action, and phase 1. Roles 1 and 2 have separate calls
and descriptor lifetimes. Role 3 is a synchronous apply at +299 inside
a parent's Before_Consume callback. The parent cannot resume while role 3
is active. Each process role can make one additional explicit invocation
for restart, status or reapply. The model adds no retry to a lock call.

- `directory`, `exclusive`, `lookup`, `validate`, `flock`,
  `closeRejected` and `release` map to the proposed submission
  primitive. Bind the borrow to the same private directory and canonical
  leaf throughout. Token 1 represents that inode on either independent
  fd. Token 2 is only reachable after the replacement mutant. For native
  comparison use device and inode, the child pin and full leaf commitment.
  Check exclusive flags 0x01000b06 and mode 0600, then existing flags
  0x01000106 with no mode only after EEXIST (17). `disappear` is restricted
  to an isolated unheld disposable fixture. Unsafe opened metadata is
  a refusal class for owner, type, mode, size, link count or ACL, with an
  independent metadata IO branch. A symlink refuses at open. Validate all
  native predicates independently. Busy needs EWOULDBLOCK (35) during
  a proved opposing hold and clean contender close. Failed release keeps
  the result Unknown even when later reads recover a Complete receipt.
- `readApply` and `readStatus` are separate Consumed reads. Apply's
  Missing branch retains that decision through acquisition and can lose
  exclusive Consumed creation. A related verified read enters public
  status. Preview admission, status authorization before and after the
  reads, Action, Claim and Receipt observations have separate boundaries.
  A partial write can be unreadable. A verified read of full bytes does
  payload sync, close and directory sync and can make an uncertain
  publication durable. An unrelated or failed read supplies no authority.
- Map `fresh`, `phaseAuth`, `wireAuth` and `send` clock inputs to
  elapsed wall and monotonic offsets from the sealed preview. Sample
  them at their respective native checks. The representatives include
  negative offsets on either clock, +299, +300 and +301. Status and
  consumed apply can observe a verified receipt at +301 without fresh
  submit authority. `resource` through `resourceClose` represent the
  resource-locked Action create and cleanup inside submission ownership.
- Slots 0–3 are Consumed, Action, Claim 1 and Receipt 1. The trusted
  records have fixed identities and wire. Verify the actual authenticated
  parent edges Preview → Consumed, Consumed → Action and Claim, and
  Claim → Receipt. A publication cut separates bytes from writer-side
  payload sync, close and directory sync. Reopen verifies the bytes and
  the relationships itself. Process crash drops fds and preserves the
  namespace and bytes. No power-loss filesystem guarantee is projected.
  This fixture has no Resolution or successor. Keep the separate native
  checks for their absence and the existing multi-phase models.
- `send` counts actual transport entry. `awaitReply` is the held POST
  interval. `observe` distinguishes matched acceptance, accepted with
  lost reply, and ambiguous exchange. Replay must independently check
  the one authorized POST, its exact body and the peer observation.
  Verify the receipt, phase, confirmation, durability and live selected
  frame against the native streams. For this fixture confirmation is
  1 for Complete and 0 otherwise, and acknowledged bytes are always 0.
  Host publication is a separate abstract input. The native host gate
  needs its own evidence.

The step label and role are in `input.op` and `input.actor`. For journal
operations use `input.slot`. Read and syscall outcomes are in `input.value`,
and preview, scan liveness and refusal close use `input.ok`. Follow the
same schedule through the public X apply/status paths and the isolated
submission primitive, then compare independent production observations.
Keep both role orientations and all existing native inputs, bounds,
deadline, ABI, historical and unrestricted controls.

## Coordinator checks

Run in the foreground in this order. Set `m=tests/socialproof/xlock/x_submission.qnt`
and `d` to a fresh coordinator-owned ITF directory under `.raven`.

```sh
raven veil install --check
python3 -B scripts/migration/formal.py raven quint check "$m"
python3 -B scripts/migration/formal.py quint test "$m" --main x_submission --match '_run$' --backend rust --seed=12345 --out-itf "$d/{test}.itf.json"
python3 -B scripts/migration/formal.py quint run "$m" --main x_submission --init init --step step --invariant safe --max-samples=1000 --max-steps=60 --backend rust --seed=12345 --verbosity=1
python3 -B scripts/migration/formal.py --seconds 180 raven quint verify "$m" --main x_submission --init init --step step --invariant safe
```

For each row run the following with its own `property` and `mutant`.

```sh
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$m" "$property" --main x_submission --init init --step "$mutant" --sim-samples 20000 --sim-steps 60 --seed 42
```

| Property | Mutant step |
| --- | --- |
| safe | stepEarlyRelease |
| safe | stepIOAsBusy |
| safe | stepBusyCloseIO |
| safe | stepArbitraryFallback |
| safe | stepForeignDirectory |
| exclusiveOwners | stepSplitOwnership |
| safe | stepDuplicateSend |
| safe | stepStaleConsume |
| safe | stepDeniedSend |
| safe | stepStaleSend |
| safe | stepSkippedClaim |
| safe | stepNestedSend |
| safe | stepFalseCompletion |
| safe | stepFamilyHostSuccess |
| safe | stepForcedUnknown |
| safe | stepFabricatedSelection |
| safe | stepUnrelatedReceipt |
| safe | stepWrongPhase |
| safe | stepFalseDenial |
| universalDeniedOrComplete | stepCleanBusy |

The last row uses only real transitions. Record all complete log paths
and terminal exits. Require a genuine violation for each negative,
including simultaneous live holds for the replacement control. Replay
the ordinary witnesses against the native consumer after the reviewed
Odin change. Formal outcomes and replay are pending.
