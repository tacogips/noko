# R4-F4 standalone workflow grants

First design against 24cd7bf. Implementation waits for explicit approval by the
read-only design reviewer. No verification result is claimed.

## Operator contract

Keep `noko workflow run [--max-steps N] [--deadline-ms N] [GRANT] FILE`.
Options precede the sole operand in any order. Keep the existing bounds,
single-use flags, separate values, help bytes and rejection of trailing options.
Every grant requires `--authorize-launch --workdir DIR` and exactly one row.

| Route | Remaining options | Transport and model |
| --- | --- | --- |
| Claude | `--claude PATH --home DIR [--model NAME]` | Existing Claude CLI and model rules |
| Codex | `--codex PATH --trusted-profile --home DIR --node ID --model NAME` | App server, gpt-6.3-astra, medium |
| Antigravity | `--antigravity PATH --scratch-root DIR --node ID --model NAME` | agy acp, gemini-4-neon, unset effort |
| Protocol | `--protocol P --grant-launcher P --executable PATH --scratch-root DIR --node ID --model M --grant-model M` | Exact profile and singleton model, unset effort |

Use the reviewed durable profile tuples for Codex and Antigravity.
Require the full offline trust attestation described by `noko ai run` for Codex.
Pi uses `pi-rpc` over RPC. Each of `cursor-acp`, `kiro-acp`, `opencode-acp`
and `muse-acp` selects its own ACP launcher. Compare both P values and both M
values byte for byte. Apply `adapter.protocol_model_valid` including the required
provider/model form for Pi. Reject aliases, defaults and foreign options.
No transport override, extra argv, inherited credentials or usage switch.

## Admission invariant

The shipped local plan exposes agent IDs and roles. It has no provider or
model field. Parameter bindings supply data only. For new routes the operator
binds one exact node ID to the selected route and model for this invocation.
Use the effective compiled plan after inheritance. Check every agent step,
including untaken branches, against that ID. Several steps may use that node.
Require at least one match and reject any second distinct agent node.
Keep Claude's existing grant across local agents. Pure plans need no grant.

For every new dispatch require all of the following.

1. Exactly one complete operator grant passed parsing and local admission.
2. The effect's step and node match an admitted pair. Its bound route,
   transport and model equal the independently authorized tuple. The selected
   adapter, executable and launch options match that grant exactly.
3. Current path checks pass. Cancellation is clear and positive time remains.
4. Only this ticket receives a fresh authorization. Consume it at most once.
   A refusal cannot select another route or retry the ticket.

No file content, executable basename, environment or catalog capability can
create authority. The operator vouches for stable offline binaries and paths.
Path checks cannot establish what arbitrary executable bytes will do.

## Ownership and failure order

* Keep the existing parser for strict `--file`, review and other consumers.
  Factor shared scanning in `odin/flowrun` with an explicit positional standalone
  mode. Do not widen the strict buffer or let review accept new selectors.
  Partial, duplicate, mixed, unknown or malformed options give the existing
  usage error before snapshot. Preserve bare help and budget precedence.
* In `odin/planhost/cli.execute_run` keep snapshot, `ph.local_caps` and
  `ph.open` with existing diagnostics. Missing authority on an agent plan
  remains denied. Use public summary, step and node views before driver creation
  or arm. Deny binding, incompatible launch, model grant or path failures with
  zero starts. Keep diagnostics static. Do not echo inputs or partial results.
* Keep pure tuple checks in flowrun and filesystem checks in Darwin helpers.
  Carry a distinct tagged standalone payload in the grant. Store the protocol
  model only in that validated payload. Leave the optional legacy model empty
  for protocols and use the absolute scratch root in the directory slot.
  Local preflight rejects slashes in the legacy field. Never trim or substitute
  a model. Require the payload in both admission and dispatch and reject
  conflicting legacy fields. Preserve zero-value Claude and durable
  `child_per_dispatch` rules. Keep new authority out of unrelated entry points.
* Check clean absolute executable files and canonical searchable directories
  before arm and again before launch. Preserve Claude's HOME and fixed PATH.
  Use `validate_codex_paths` on the supplied directories. Require caller-owned
  private workdir and empty private home strictly below it. Pass only HOME and
  CODEX_HOME pointing there. Require an executable named `agy` and private
  disjoint scratch for Antigravity. Use `validate_protocol_paths` for protocols.
  Require empty private disjoint roots and an owned executable outside both
  closed to other writers. Reject symlinks and aliases. Never empty a supplied
  directory to make it eligible. Refuse reuse if required isolation is lost.
* Keep `local.execute`, the slot bridge, `agent_job_run` and settlement intact.
  Check effect identity before worker start. Share `run_grant_step` helpers.
  Build the step from the binding and authorization from the operator grant.
  Use existing Claude, Codex and Antigravity calls and
  `authorize_protocol` with `run_protocol_step`. Use Deny_All and NoTools.
  Keep the original run, step, node and ticket identity, projected input,
  remaining deadline, cancel poll, MAX_TEXT_BYTES, 1 MiB stream and 4096 events.
* Preserve `map_outcome`. Only complete evidence with no error and clean
  shutdown permits result publication. Keep cancellation, timeout and allocation
  failures distinct. Ambiguous completion, overflow, late refusal or cleanup
  failure cannot produce success or trigger fallback. Preserve existing
  advisory eligibility. Complete once, reap children and join every started
  worker before slot reuse or return. A refused start owes no join.
* Borrow argv and immutable binding storage through the last join. Wipe the
  snapshot after open. Release the plan after execution. Copy projected input
  before launch and result bytes before freeing the outcome. Defer
  `free_protocol_authorization` after successful acquisition and
  `free_step_outcome` for returned outcomes with the original allocator.
  Check allocation failure and partial rollback. Remove only owned scratch.

## Local coverage limits

| Case | Required observation | Evidence boundary |
| --- | --- | --- |
| Reviewer role or unsatisfied dependency | Existing admission denial, zero launches | No elevation of local capabilities |
| File-authored provider or transport fields | Existing schema rejection | Test incompatible typed tuples directly too |
| Distinct agent IDs under one new grant | Denied before first effect | No per-node routing table |
| Peer rejects model during negotiation | One launch, no successful result or retry | Peer support is unknowable before launch |
| Missing Darwin binding or pinned tool | Gate fails with prerequisite named | No simulated pass or skipped route |

## Acceptance and proof

Under `tests/standalone_profiles` run real debug and `-o:speed` noko subprocesses
for all eight routes. Use a synthetic literal seed, projected agent and final
pass. Give each bounded fake a distinct marker outside checked directories.
Independently assert exact argv, cwd, environment, wire order, model, prompt,
launch count, exit, stdout and stderr. Check Pi slash handling, each ACP
identity, agy basename, Codex trust and private home, and legacy Claude with
and without a model. Keep existing CLI oracles intact.

Prove zero starts with host counters and absent markers for missing consent,
no grant, wrong or mixed selectors, late flags, wrong node, later mismatched
branch, launcher or model mismatch, invalid transport, non-directory workdir,
symlink, exposed or populated home, sibling Codex home and overlapping scratch.
Test help, strict run, review isolation, invalid file precedence and pure runs.
Exercise refusal after path change, malformed or truncated replies, oversized
output, missing evidence, deadline stall and cancellation before and during
work. Synchronize on fake readiness. Bound waits and capture. Require one
completion per start, balanced joins, no surviving recorded PID, no leaked
scratch and no second launch. Run checked allocator and failure injection cases.

Prove in runnable Lean that selection returns a route iff exactly one eligible
grant agrees with every bound step and launch fact. Prove uniqueness and
denial on mismatch from an independent predicate over finite routes and lists.
Include empty and conflicting cases. No admits or new axioms. This covers the
pure decision only. Native tests establish path, process and lifetime behavior.

Model parse, bind, refuse, dispatch, cancel, settle and join in Quint.
Record init and each action's inputs. Require deterministic witnesses for
each route, rejection class and stop race. Replay from an external Odin
consumer through the public production decision using decoded inputs alone.
Compare denial, route, binding, model and dispatch eligibility after every
step. Check lifecycle observations against production host events separately.
Require targeted mutants to diverge on their intended witness, including
first-grant wins, swapped ACP, ignored node/model/path, fallback on cancellation
and missing join. Compilation failure never counts as mutant detection.

Compare pinned package dependency reports before and after. Keep headless
planhost on core and flowplan. Keep flowrun independent of planhost, runhost
and aicli. Exercise public imports and reject private helper access. Leave
vendor, gitlinks, durable formats, runhost, quota and usage unchanged.

## Integration handoff

After approval add `verify:standalone-profiles` in mise.toml and the test
aggregate. Include proof, model, replay, mutants, imports and native fixtures.
Retain all prior gates. Use pinned mise tools only. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Create
`mktemp -d "$root/run.XXXXXXXX"` for isolated HOME, TMPDIR, TMP, TEMP and
synthetic data. Separate build, traces and evidence under run-specific
`.raven` paths. Clean only owned scratch. No network, real launchers,
credentials, user workspaces, UI or services.

Verification owns these foreground commands once. Record final exit status
and complete log path for each. Incomplete evidence leaves the gate open.

```sh
git diff --check HEAD
mise run --jobs 1 verify:standalone-profiles ::: test:flowrun ::: test:planhost ::: verify:protocol-routes
```

The coordinator runs `mise run test` on integrated sources.

## Implementation notes

Status after the first implementation pass. No gate result is claimed here.
The verification log owns pass and fail evidence.

Where the code lives.

* `odin/flowrun/standalone.odin` holds the pure decision. `standalone_select`
  returns a route only for exactly one complete offer whose static facts agree
  and whose node equals every agent node. `standalone_admit` runs it on a parsed
  grant. `standalone_effect_ok` is the per-effect identity check.
* `odin/flowrun/decide.odin` keeps `decide` as the strict entry. The new
  `decide_standalone` shares one scan and adds the Codex, Antigravity and
  protocol rows. The strict entry reports every new selector as usage.
* `odin/flowrun/standalone_darwin.odin` holds the filesystem checks. Codex uses
  `validate_codex_paths`, protocols use `validate_protocol_paths` and
  Antigravity uses a private disjoint scratch check with the `agy` name.
* `Grant` gains a tagged `Standalone` payload. Codex and Antigravity keep their
  durable model in `Grant.model` and set `child_per_dispatch`. Protocol grants
  keep the model only in the payload and the scratch root in `home`. Each
  dispatch gets a fresh child of that root, removed after the turn. The root is
  checked before arm. The child is checked again before launch.
* `run_grant_step` checks effect identity first, then dispatches through the
  existing Claude, Codex and Antigravity calls or `authorize_protocol` with
  `run_protocol_step`. A copy failure maps to out of memory with no launch.
* `host_start` and `start_agent_worker` refuse an effect on another node. A
  refused start owes no join.
* `odin/planhost/cli/cli.odin` selects the positional parser only for the plain
  form. After `ph.open` it checks every agent node and calls the new
  `check_grant` host hook before the driver and the signals exist. A missing
  hook denies every standalone grant. Diagnostics stay the static `denied` line.

Operator notes.

* A new grant on a plan without any agent step is denied. The node binding must
  match at least one agent step.
* Codex needs an empty private home strictly below the private workdir. The
  home is a root. Dispatch uses a fresh child of it.
* A protocol workdir must be an empty private directory. The scratch root must
  be a private empty directory outside it. The launcher must be owned by the
  caller and closed to other writers.
* Help bytes are unchanged.

Local coverage limits that remain open.

| Case | Status |
| --- | --- |
| Mutants for a missing join and a fallback after cancellation | Not mutated here. Native fixtures check one launch, a reaped launcher and exit 130. The replay mutants cover selection, binding, model, path and effect identity |
| Oversized provider output | Covered by the bounded adapter and flowrun tests. The CLI fixtures do not emit oversized frames |
| Peer rejects the model during negotiation | Covered as a failed single launch for Pi, Cursor and Kiro fakes. Other peers have no negotiation step to reject |
| Review isolation | Covered by the unit test on the strict entry. No CLI fixture drives the review command with a new selector |
| Allocation failure injection of the new copies | Covered by the checked allocator in the package tests. No failing allocator drives `authorize_protocol` |
