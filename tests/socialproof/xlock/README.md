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

## Fresh native primitive projections

`submission_primitive.py` joins one committed ITF member to a fresh audited
candidate lockprobe trial. It calls the reviewed `submission_witness.Trial`
and preserves the original trial record, sealed event areas, shared counter,
both pipe directions and empty child logs. The parent also records its
inventory checkpoints and launch and reap boundaries. The trial runs in the
existing private offline fixture. Keep the build and evidence directories in
place, private, on the same Darwin host through verification.

| ITF member stem | Native fixture and fixed mapping | Projected steps |
| --- | --- | --- |
| `reversed_creator_holder_run` | Absent, reverse. Native roles 1 and 2 map to ITF actors 1 and 2. | 0, 1, 5, 10–17 |
| `disappearance_run` | Existing disposable inode. Native role 2 is ITF actor 2 and starts first. Role 1 is a companion control. | 0, 1, 5–8 |
| `symlink_refusal_run` | Symlink to the synthetic sentinel. Native role 1 is ITF actor 1. Role 2 is a companion control. | 0, 1, 5–7 |
| `unsafe_refusal_run` | Regular 0644 file in the private directory. Native role 1 is ITF actor 1. Role 2 is a companion control. | 0, 1, 5–9 |

Both native roles must independently pass the approved reader and pair
proof. Companion observations establish the physical control and remain
outside the ITF actor map. The verifier reports projected lock observations
with event, invocation, lifetime and interval references, and reports
unmatched steps and fields as open. The primitive cannot observe X admission,
Missing Consumed reads, protected X work, public result, peer or host
publication. The reversed trial's peer directory check occurs after the
creator gap. To compare the ITF ordering at steps 9–10 would require a
separate pre-exclusive pause after the peer's successful code 6 and before its
first code 8, with the peer paused before the creator's open. The successful
peer directory validation is still required for the later projected open.
The held prefix has the actual child return, held inventory and independent
same-inode parent conflict. The checked primitive teardown is reported
separately. Step 45 needs an X-scoped release after the missing X work and
return authorization.

From the checkout root, run the projection fixtures separately from the
native capture.

```sh
python3 -B -m unittest discover -s tests/socialproof/xlock -p 'submission_primitive_test.py'
```

For each directed member use a new plan name, sample number and capture
directory name. Use the approved ITF generation summary and its independently
recorded digest. Set `private` to the canonical path of a private 0700
coordinator-owned build and capture directory. It contains a private 0600
`build.json` for the four approved helper configurations and the boundary
hook. Use the independently recorded build digest and the checked consumer
revision. Keep the existing primitive matrix and all its controls as a
separate gate. The selective capture below adds one bound trial per member.

```sh
# Set name to the member stem from the table and itf_root to its original ITF root.
args=(
  --private "$private" --build build.json --build-sha256 "$build_sha"
  --revision "$checked_consumer_revision"
  --summary "$itf_summary" --summary-sha256 "$itf_summary_sha"
  --name "named/$name.itf.json" --itf "$itf_root/named/$name.itf.json"
  --sample "$sample" --plan "$name-$sample.plan.json" --trial "$name-$sample"
)
script=tests/socialproof/xlock/submission_primitive.py
python3 -B "$script" "${args[@]}" prepare
# Record the plan digest and complete foreground log before launching capture.
python3 -B "$script" "${args[@]}" capture --plan-sha256 "$plan_sha"
# Use the binding digest emitted before child launch and the evidence digest
# emitted after cleanup, both from this capture's original foreground log.
python3 -B "$script" "${args[@]}" verify --plan-sha256 "$plan_sha" \
  --binding-sha256 "$binding_sha" --evidence-sha256 "$evidence_sha"
```

Record each command, complete foreground log path, terminal exit,
commitment and original evidence bundle. Preserve any failed trial and its
inputs. The private bundle contains exact synthetic exec operands and raw
streams. Share the projection report and digests in the handoff. A verified
projection reports `status: partial` and `accepted: false`. Exit zero records
agreement on the listed projection. Any mismatch or missing retained
evidence exits nonzero. Keep full ITF replay and the broader coordination
gates open. The historical `xphys3` output has no pre-launch ITF binding
and is ineligible for these commands.
