# Noko fixed Claude profile

First design. Implementation waits for explicit approval from read-only design review.

## Contract

| Sealed Claude Code tuple under `claude` | Validated model inspection | Active profile operations |
| --- | --- | --- |
| `claude-sonnet-5-6`, medium | Show 5.6 | Apply all existing checks |
| `claude-sonnet-5-5`, medium | Show 5.5 | Refuse the entire catalog |
| Any other fixed Claude tuple | Refuse | Refuse |

The table assumes a valid binding and snapshot. Inspection grants no authority.
An unused old slot also blocks resume and model set, including retries.
Never upgrade a binding in place. Start a new run with a new ID and explicit
launch authorization to use 5.6. Existing strict session opens, including
status and recovery through `profile_open`, may reject old catalogs.
Compatibility covers `workflow model inspect`, its typed snapshot and one
further observation.

## Completed pre-plan observation

The workflow CLI `status` and terminal `resume` may show a completed native
`NOKOHST3` run that sealed `claude-sonnet-5-5`. All integrity, journal,
result, history, terminal and exact receipt checks must pass. The read writes
nothing, starts nothing and grants nothing. Live, pending, plan and damaged
records stay refused. So do set, cancel, continue, rerun and control. See
[the reviewed design](noko-read-terminal-legacy-profile.md).

Keep IDs, tags, CLI grammar, roles, other profiles and explicit model routes.
Keep standalone Claude model choice and legacy two-model switching.
Preserve catalog order, default membership, exact retry precedence, atomic
step masks and the last matching anchor strictly before dispatch.
Leave historical notes, usage, costs, workflow tooling and gitlinks untouched.

## Ownership and failure

* `odin/modelswitch/profile.odin` owns the active fixed model constant and
  `profile_spec`. Reuse it in `runhost/types.odin` for `HELP_MODEL_SET`.
  Only `claude` selects this profile. Reject either raw model as an ID and
  any supplied fixed-profile model. Keep policy pure and allocation free.
* `odin/runhost/profile.odin` owns the codec. Today fixed slots discard
  model bytes and resolve through the current table. Simply admitting 5.5
  would display 5.6. Share one bounded parser with a private inspection
  result that retains the exact old Claude slot separately from launch
  authority. Allow only that extra exact tuple on inspection. Keep
  `profile_manifest_decode` strict. Never pass historical results to
  encoding, grant construction, authorization or dispatch. The parser and
  its result stay `@(private)`. Add no exported type or procedure for them.
  Outside `runhost`, historical values are visible only through
  `runhost.model_inspect` and its opaque snapshot accessors.
* Preserve `NOKOPRF1`, size and length checks, exact tags, adapter, effort,
  model bytes, protocol grammar, sorted unique IDs, member default, exact
  end and trailing digest. Verify the v3 commitment over the original
  framed bytes under `noko-profile-manifest-v1`. Never normalize and rehash.
* In `model_host_darwin.odin` use the inspection result only for
  `.Model_Inspect` in `model_operation`. Share sealed tuple lookup between
  JSON and `model_inspect_darwin.odin` choices. Cover default, catalog,
  desired and dispatched values. Keep binding, plan, pin, lock, history
  identity, revision, mask, journal and anchor validation through the
  final snapshot. Keep `model_load` and `NOKOPHS1` semantics. Own bounded
  values in the context. Borrow views only during rendering or the sink.
  Release locks, descriptors and allocator-owned storage on every exit.
* Keep `profile_host_darwin.odin` preflight and exact whole-catalog resume.
  Recompute every `noko-launch-profile-v1` fingerprint with framed adapter
  and effort, resolved model, ID, policy, executable path and digest,
  workdir and private root. Rehash the selected executable before start.
  Inspection can validate committed bytes only. It cannot authenticate
  a grant without its inputs. A current tuple with a stale fingerprint
  must fail authorization even if its commitment is valid.
* Use existing validation and grant failures. Reject invalid evidence
  before publishing a selection or starting a child. Never fall back,
  repair or relabel. Failed inspection yields no partial snapshot.

## Offline acceptance

1. Extend modelswitch and runhost tests with independent literal tuples,
   fixed-model resolution, both raw IDs, exact encoding and fingerprint
   vectors. Hold every other grant input constant across versions.
   Reject wrong effort, adapter, suffix, truncation, trailing bytes,
   reordered entries and bad commitment. Recompute inner checksums where
   needed to reach the intended check.
2. In `tests/launch_profiles` build independent synthetic v3 fixtures with
   matching binding, manifest, history and journal. Include a live resumable
   mixed catalog with a prior selection and dispatch. Inspect twice via
   CLI and typed consumer without provider files. Verify exact old values,
   revisions and effects. With valid fakes restored, refuse set and resume
   even with another slot selected. Compare durable bytes before and after
   and require zero starts. Test old bytes with a current fingerprint,
   current bytes with an old fingerprint, corrupt history and drift in an
   unused grant separately. Prove fresh 5.6 run, switch and resume succeed.
3. Check ordered model-set help and discovery. Record actual child argv.
   Require exactly one `--model claude-sonnet-5-6` and one `--effort medium`
   for fixed Claude. Reject missing, duplicate and conflicting arguments.
   Keep environment, workdir and private child checks. Update explicit
   Claude examples in `tests/standalone_profiles` and `tests/fanout_window`
   and check the model argument before fake replies. Preserve omitted
   model cases and their existing effort rules.

## Proof and integration

Extend `odin/modelswitch/proofs/Modelswitch.lean` with an executable
catalog decision and a checked theorem. For any selected slot, launch
acceptance implies every sealed slot is current and matches its grant.
Derive refusal for any historical Claude member regardless of fingerprint
equality. Show valid old inspection preserves the model and valid current
launch is reachable. No admits or new axioms. Treat digest equality as an
input. Native tests cover framing, storage and process behavior.

Add `odin/runhost/profile_authority.qnt` to the existing launch profile
gate. Keep `profile.qnt`, its replay and its mutants unchanged. The new
model makes independent inspection and authorization decisions. Record
operation and inputs from init onward. Add deterministic `_run` witnesses
for both versions, unused old slots and mismatched grants. Run it through
Raven with `safe 1000 60 12345`.

Replay it from a separate consumer in `tests/launch_profiles/replay`.
The consumer uses only exported APIs.

* Inspection calls `runhost.model_inspect`. It reads the displayed default,
  catalog, desired and dispatched values through snapshot accessors. This
  runs the production private parser and sealed lookup.
* Authorization calls `profile_manifest_decode`,
  `profile_manifest_commitment`, `profile_manifest_model` and
  `profile_manifest_authorizes` with synthetic grants. A strict decode
  refusal is an authorization refusal. Grant paths are synthetic strings.

The launch profile harness builds a closed set of synthetic v3 stores in
its private scratch with an independent encoder. Each has a matching
binding, manifest, source, history and journal. The harness passes their
root and run IDs to the consumer. Trace inputs select one fixture.
Authorization reads the manifest bytes of that same fixture. A missing or
unmapped fixture is a replay fault and never an expected refusal.

Compare decisions and displayed models at init and each step. Build mutants
from a scratch copy of production sources. Relabeling on inspection,
accepting old grants and ignoring unused fingerprint drift must each
diverge at the intended step. A compile failure does not count.

Keep a public consumer check for `model_inspect`. Add a negative import
probe that must fail to build when it names the private inspection parser.

Wire additions into `mise.toml` under the existing aggregate tasks.
Retain both Modelswitch Lean runs, `profile.qnt` and `model.qnt` checks,
Rust witnesses, both `safe 1000 60 12345` replays and all companion gates
and counts. Keep external public API consumers and transitive dependency
checks. Modelswitch stays independent of host, store, runtime and providers.
Keep adapter independent of modelswitch and CLI. Run checked single-thread
Odin tests with bad memory fatal and real noko and driver binaries in
debug and `-o:speed`.

Use pinned mise tools. Fail on missing prerequisites. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private scratch and point
TMPDIR, TMP and TEMP there. Isolate synthetic HOME, stores and workdirs.
Use Raven build runs for binaries and separate traces under `.raven`.
Clean only the owned scratch run. Use bounded offline fakes only.
No live providers, secrets, personal files, UI, network or external services.

Verification owns one foreground pass and records exit status and complete
log path for each command. An incomplete log leaves the gate open.

```sh
git diff --check HEAD
mise run --jobs 1 test:launch-profiles ::: test:model-switch ::: verify:standalone-profiles ::: verify:fanout-window ::: verify:discovery
```

The coordinator runs `mise run test` on integrated sources. This design
claims no verification result.
