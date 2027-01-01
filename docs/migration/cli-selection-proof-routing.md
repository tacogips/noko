# Offline proof routing in the CLI selection witness

Design against `53943b3295511c9a8af18d74f21c24be63b1494c`. Implementation,
review and verification remain open. Limit the repair to
`tests/test_completion/check.py`. The invariant is that each real task body
reaches exactly its independently specified commands through the decisive
event. A clean case must finish its entire task. A refusal must reach the
intended predicate with the expected bytes, status and diagnostic and stop
there. No simulated event supplies formal evidence.

## Evidence and attribution

The supplied `.riela/incoming/tct98b.log` at this revision reports nine
methods OK on Python 3.13.18, including the standalone selections, roster
controls, help and Docs bodies and exact Docs write wrapper. The complementary
`.riela/incoming/tct98c.log` reports 12 methods and 196 failures. Its eight
transcript, GraphQL and sandbox methods, wrapped build test and help flowgraph
failure test report OK. Count the FAIL headers once, excluding progress
echoes. There are 195 matrix failures and one separate receipt canary failure.
Neither log records a separate process exit. These observations do not seal
either mode or establish a parent run.

| verify task | Default targets in order | Failures | First visible obstruction in c |
|---|---|---:|---|
| connector-base | secret 3, registry 2, transport 7, auth 6, canceller 1 | 5 | Only clean cases reach the group after all readers |
| google-auth | google 11, registry 2, auth 6 | 30 | Wrapped signin check before any producer |
| web-fetch | web 16 | 10 | Address scan reports missing file, then wrapped prove refused |
| notion-write | notion 28, registry 2, transport 7, named main 1 | 40 | Group refused before vectors |
| calendar | calendar 10, registry 2 | 20 | Wrapped change check before replay build |
| gmail-write | gmailwrite 31, gmailcli 7 | 20 | Wrapped Upload prove before scans and evaluation |
| prompt-receipt | store 7, runhost CLI 8, consumer 14 | 30 + 1 | Empty runstore glob diagnostic, then wrapped original refused, including canary case |
| prompt-turns | repair 8, frame 3, input 3, native 7 | 40 | Missing runprogress glob at direct import equality, zero producers, no wrapper reached |

The last seven tasks have 19 targets times ten variants. On bad cases an
early exit 1 can coincide with the expected task status. The unexpected
event or zero reached count exposes that false match. The negative grep
conditions in web and receipt can treat an IO error as no match. Turns
fails earlier because the extracted import list is empty. Its later wrapper
failure is predicted from source. No log demonstrates a broken proof,
wrong unit count or successful canary scan here.

* [Whole reports](final-verdict-shell.md) and
  [the evidence reconciliation](evidence-verdict-reconciliation.md) preserve
  REQ-system-11, ENG-R082 and REQ-engine-17. The historical comparison
  `66b850b6` to `9890a9604` used 405 baseline cases and 451 candidate cases
  (45 × 10 plus canary). The latter probe succeeded but its enclosing runner
  failed an adjacent mode check. Keep the original predicate distinctions.
  At `9890a9604` the bodies directly called `.raven/raven`, Gmail used
  `lean --run`, prompts used the selected absolute Lean executable, and
  a failed mutant alone sufficed. The original fake served those commands.
  `5fbddcae0` separately pinned the simulated artifact dispatch.
* Inspect the mise.toml diffs at `5da2b5774` (individual wrapping, replay
  and stricter prompt failure), `15da8084f` (three vector evaluations)
  and `16dca4ef3` (Hop and Publish groups). The older Python branch still
  falls through to generic check then unexpected. Its direct Raven tuples,
  silent mutant exit 1 and direct Lean vector branches cannot witness the
  new calls. This mismatch already exists at `b3a410815`. Comparing that
  revision to HEAD changes only help and both Docs bodies in mise.toml.
  The existing SCANNED_SOURCES globs also predate the candidate. The logged
  missing inputs are a separate fixture provisioning problem. Git contains
  the paths, including runprogress/admission.odin and evidence.odin supplying
  the three imports. The logs alone cannot identify why they were missing.
* [Single-log selection](cli-selection-acceptance-counts.md) deliberately
  scoped `aef273d06` to the new CLI work and the Docs write exception.
  `53943b329` corrected the candidate's inherited flowgraph descriptor
  assertion. Neither repairs the eight older routes. No runtime comparison
  of identical full trees is supplied. Keep the original
  [receipt](noko-prompt-receipt.md) and [turns](noko-prompt-authorized-turns.md)
  requirements. The supplied design prompt, prior handoffs and tracked
  designs are the available instructions. No separate historical workflow
  prompt archive was identified in this checkout.

### Separate candidate issue

At `aef273d06`, assert_cli_order added a second literal helper path
(now line 1064) beside the exact guard at 754. Under
`tests/noko_artifact/check.py` mock_dispatch_error and script_inventory,
only one occurrence is credited and this fixture is absent from
ROLLOUT_SCRIPTS. This predicts an extra routed script independently of the
196 failures. See [inventory repair](repair-reuse-inventory.md).
Keep the single literal SHELL_DOUBLE assignment and exact two-line guard
unchanged. In the test only, reuse the unique Google Auth helper path
extracted with shlex by test_wrapped_build_routes_only_the_exact_prefix
for the expected Docs build check. Require one extraction, exact argv and
the following matching fake build. The independently pinned guard accepts
only the exact path and prefix, so changing both TOML sites still fails.
Keep the bad delimiter control and add a changed Docs helper path control.
Do not split strings to hide hits, change discovery or grant another credit.
Track this delta separately from formal routing and require the inventory
gate. If handled separately it remains a blocker.

## Exact command contract

Use the unmodified tomllib run strings and the private shell environment.
Below T is the resolved fixture root, W is T/run, F means exactly
`python -B scripts/migration/formal.py`, R means the literal token
`.raven/raven`, and C means `odin/connectors`. Expand paths as single
argv elements without normalizing observed spellings. Every F runs at T,
with RAVEN_RUN_DIR=W, private HOME and temp variables and the selected
release setting. RAVEN_LEAN_SRC and RAVEN_RUNNER must be absent except
where specified. Require each listed occurrence once at its indicated
position, independent of mode unless explicitly repeated.

| mise.toml section | Ordered events and surrounding calls |
|---|---|
| connector-base 2224 | After all mode rows and the single canceller reader, F group verify:connector-base, F R quint check C/auth/refresh.qnt, build tests/connector_base/vectors then C/auth/replay. Preserve drivers, CLI, proofs with both outputs, runs and mutants. Neither F on any row refusal. |
| google-auth 2285 | After three deps, F R quint check C/google/signin.qnt, build C/google/replay, tests/google_auth/check.py model W/replay W/model, then mode rows. |
| web-fetch 2427 | After two deps, real hole scan on C/transport/proofs/Address.lean, F R lean prove that file, build tests/web_fetch/vectors, tests/web_fetch/check.py proofs W/vectors W/proofs, then web. Keep fuzz, run and mutants. |
| notion-write 2892 | After deps, F group verify:notion-write, build tests/notion_write/vectors, tests/notion_write/cases.py proofs W/vectors, then mode rows including the separately built named binary. |
| calendar 2941 | After three deps, F R quint check C/calendar/change.qnt, build C/calendar/replay, tests/calendar/check.py model W/replay W/model, then mode rows. |
| gmail-write 3019 | After four deps, F R lean prove C/gmailwrite/proofs/Upload.lean, real forbidden-term and nine named theorem scans, F --stdout lean --run C/gmailwrite/proofs/Upload.lean into W/lean.txt. For each reached mode build tests/gmail_write/vectors, run W/MODE/vectors without arguments, require 352 lines and cmp before that mode's rows. |
| gdocs-write 2390 vicinity | Retain the existing independent scan, F R lean prove C/googledocs/proofs/Upload.lean, vectors build and write_check.py proofs sequence and all dedicated mutation tests. No extension to read or help. |

For the two groups independently require the literal single primary pairs
`("proof", "odin/connectors/transport/proofs/Hop.lean")` and
`("proof", "odin/connectors/notion/proofs/Publish.lean")` respectively.
Check the two entries of the literal GROUPS assignment in
`scripts/migration/formal_gates.py` as data with ast.parse and literal_eval
on the selected keys and values. Require one unambiguous assignment and
unique keys, reject expansion or rebinding, compare to frozen expectations.
Never import or execute the module. Keep the old inner proof tuples as
independent cross-checks. Record one group call, never fictitious child
calls. In formal.py main the group has exactly one gate and default options.
formal_group.dispatch selects the requested paths, validate_plan requires
the matching kind and path, and capture maps proof to lean prove. That
establishes the intended primary mapping only. Dependency closure, actual
plan, drift, origins, reuse, streams and successful execution still need
production evidence. A group cannot replace the separate refresh check.

### Prompt commands at 3731 and 3821

| Parameter | receipt | turns |
|---|---|---|
| P | odin/runstore/proofs/PromptReceipt.lean | odin/runhost/proofs/PromptTurns.lean |
| I | odin/runstore/proofs/PromptVectors.lean.in | odin/runhost/proofs/PromptTurnsVectors.lean.in |
| Q | odin/runhost/prompt_receipt.qnt | odin/runhost/prompt_turns.qnt |
| runner | odin/runhost/prompt_replay | odin/runhost/prompt_turns_replay |
| Odin vectors package, arguments, rows | odin/runstore/prompt_vectors, none, 280 | odin/runhost/prompt_turns_replay, vectors, 3466 |

1. Keep dependency and real import predicates first. Receipt requires its
   positive host scan and negative runstore scan. Turns requires exactly
   `../flowrun ../recovery ../runstate ` from non-test direct imports.
   Require F R lean prove P with RAVEN_LEAN_SRC=T. Next require the same
   command with P replaced by W/lean-control/basename(P), then
   W/lean-mutant/basename(P), each with its own parent as source root.
   Keep real cp, sed and cmp. Check original bytes against staged input,
   identical control and exactly one prescribed substitution in the mutant.
   Receipt changes `decide (renewal ≤ ceiling)` to
   `decide (renewal ≤ ceiling + 1)`. Turns changes
   `o.evidence == cleanEvidence` to
   `(o.evidence == cleanEvidence || o.evidence == 511)`.
2. Original and control return zero. Only the exact validated mutant emits
   `error: offline mutant fixture\n` on stderr and exits 1. Require the exact
   captured W/lean-mutant.log and the real shell status and
   `error:|error\(` check. Never classify unexpected dispatch as mutation
   evidence. This synthetic diagnostic exercises the guard only.
3. Require the exact fake `mise where github:leanprover/lean4` lookup and
   its first executable L=T/lean/.mise-bins/lean. Check generated G at
   W/vectors/Vectors.lean equals P bytes followed by I bytes. Require
   F --input P --input I L G with merged output to W/vectors/lean.log.
   Keep grep into lean.txt, build with -vet and -o:$check_tool, invoke
   W/vectors/odin-vectors with the table arguments, count and cmp. Receipt
   then calls tests/prompt_receipt/private_check.py W.
4. Run the original rows in each mode. Keep receipt's seed and log scan
   after all rows and turns' wrapped CLI build, check.py invocation and
   scenario summary check after each completed mode. Only after success
   require F R quint check Q then F R quint test Q safe 1000 60 12345
   with RAVEN_RUNNER set only on test to the listed runner. End with
   `python -B odin/runhost/prompt_check.py W` or
   `python -B odin/runhost/prompt_turns_check.py W`. No suffix after
   refusal or canary. Keep completed earlier mode checks.

formal.py eval_command and formal_gates.DIRECT pin the three evaluation
shapes and products. Gmail separates stdout, prompts pass ordered inputs
and generated source. simulation_replay forwards the Raven tail and runner
with its simulation shim. A wrapped test still needs real replay. The
offline harness cannot establish solver output, model safety, proof failure
cause, cache correctness or equality of real vector implementations.

## Test-only interface and ownership

Keep Selection, run_shell_case's five return values, existing assertion
interfaces and all public and production APIs unchanged. Suggested private
Python types and signatures follow. Use frozen dataclasses and Python
value equality.

```python
@dataclass(frozen=True)
class Route:
    argv: tuple[str, ...]  # includes python, -B, script
    lean_src: str | None
    runner: str | None
    reply: Literal["ok", "mutant", "gmail", "receipt", "turns"]

Event = dict[str, object]
def proof_routes(task: str, tree: Path) -> tuple[Route, ...]: ...
def assert_group_sources(self, source: str) -> None: ...
def assert_proof_order(self, task: str, tree: Path, events: list[Event],
                       reached: int, terminal: bool) -> None: ...
```

* run_shell_case owns the private TemporaryDirectory, staged source copies,
  doubles, config and journal through foreground shell exit and collection.
  Keep the 90-second case bound. Check each required SCANNED_SOURCES
  pattern before dispatch, including package-github's inline scan. Require
  actual readable files, populated globs and complete staging. The
  coordinator must supply the complete same-revision working sources,
  including all top-level runprogress, runstore and pkgstore/local Odin
  files, proofs, templates, host and existing helper files. Compare the
  staged names to the full source inventory before acceptance. A partial
  sparse tree is missing evidence even if some files match. No permanent
  Git fallback, generated stand-ins or suppression of stderr. Preserve real
  grep, ls, sed, cmp, wc, cat, inline code and shell predicates. Collect
  vector and mutant bytes before cleanup separately from unit logs.
  Return owned snapshots, never reopen expired scratch paths.
* Serialize only the task's literal routes to its existing config. Use
  independent fixed command tuples, cross-check individual inner tails
  against RAVEN_CALLS where applicable. No inference from the run string,
  event stream or wrapper implementation. Preserve the dedicated Docs
  write branch and its exact event schema. For the other eight tasks
  intercept formal.py before generic check logging. Compare full invocation,
  private executable, cwd and environment including unset versus empty.
  Reject zero or ambiguous matches with unexpected(), including calls in
  tasks with no route. Never add formal.py to PYTHON_CHECKS. Record one
  proof_wrapper event with actual argv, cwd, source root, runner, reply
  and synthetic status. Never exec, import or copy formal tooling.
* Replace obsolete direct successes with rejecting traps for direct Raven,
  Lean and Quint including the private paths. Keep fake mise lookup confined
  to prompts. Retain existing fake Odin producers with exact task, path,
  mode and args. Emit the same deterministic newline-terminated zero-based
  `vector i` or `V i` rows for the designated wrapper and corresponding
  fake binary, through the actual shell redirections. Never prefill a file,
  copy one side to the other or fake cmp. Leave the real reader, adapter,
  build dispatch, nested storage stub and private PATH isolation intact.
* Call assert_proof_order from the full-body assertions for the eight tasks
  including canary, separately from the isolated build-prefix microtest
  and existing assert_cli_order. Compare the complete ordered journal with
  expected calls, using assert_traversal and assert_verdicts for the exact
  producer and reader fields. Pin surrounding deps, builds, check scripts,
  arguments, paths and terminal events from the reviewed bodies, including
  release-only calls. Use the same independent build expectation as Docs.
  For scans needing an order witness, extend the private grep forwarding
  precedent only for the exact task argv, journal and run real grep.
  Include prompt log scans with the expected expanded names. Check the
  vector comparison positions with real forwarding or exact source
  adjacency assertions plus mismatch controls. No dropped unknown events.
  Derive expected prefixes from the intended target and case, never from
  actual progress. Require the failed reader to be last on row refusal
  (even forced acceptance), the canary scan last on canary refusal, and
  the existing terminal last on clean traversal. Equality of ordered lists
  detects deletion, duplication and movement even if all replies succeed.

## Reproducible controls and acceptance

For each mutation start with the same clean private case, require exactly
one intended replacement in the in-memory task block or fixture, and assert
the unchanged prefix and specific detection point. Do not edit tracked
inputs. Use existing run_shell_case and subTest with the task and mutation
named. No alternate executable may escape the private doubles.

1. For each formal site omit, duplicate and move across the nearest observed
   boundary. Require order failure even on shell exit zero. For data-dependent
   failures assert the precise first broken product or consumer. Substitute
   python3, -IB, a wrong script, direct private tool, wrong R token,
   extra option, wrong action, another task's valid path or group and an
   extra argument. Require unexpected, no credited route and no downstream
   success. Try a wrapped call in a task with none. Swap the two group
   mappings, change kind, omit or add a member in source strings and
   require the static mapping assertion to fail even with identical argv.
2. Independently remove or swap each prompt input, change G or L, change
   source root, control bytes, substitution, runner, Q, safe, each numeric
   argument or check/test order. Remove Gmail --stdout. Exercise mutant
   success, silent 1, diagnostic with status 2 and valid diagnostic with
   status 1 using localized double mutations. Only the last traverses.
   Inject a failed ordinary wrapper and require its actual shell failure
   path. Trap missing and partial source staging separately. Seed a web
   proof hole, remove one required Gmail theorem and break the prompt
   import controls. Require stops at the real predicates.
3. For each evaluation truncate the fake native grid by one row and then
   independently change one value at equal count. Require count and cmp
   failures respectively before the next unit. Corrupt the wrapper side
   independently. Check both release modes for Gmail. Preserve the seeded
   receipt canary after all clean readers and fail the turns scenario
   summary before replay. Keep all existing build, selector, adapter,
   Docs order and flowgraph controls.
4. On the sealed implementation the coordinator collects both complete
   invocations in isolated roots with the pinned interpreter.

   ```sh
   env -u ODIN_CHECK_RELEASE python3 -B tests/test_completion/check.py -v
   env ODIN_CHECK_RELEASE=1 python3 -B tests/test_completion/check.py -v
   ```

   Require all 21 existing methods plus additions, no skips. Preserve
   17 tasks and 45 default targets including both Docs tasks, plus two
   help targets. Release adds a second mode except web, both Apple tasks
   and the single canceller, giving 88 targets including help. Require
   470 and 880 target cases respectively before separate controls.
   Storage 30 and 2 stay clean peers. Flowgraph stays unread with separate
   stdout and stderr. Keep standalone historical 26, current 28 and
   registry 2, frozen 8+1, 5, 26+2 and 2 memberships, one original log
   per invocation, all names, fixture paths, flags, mode rules, memory
   failure and thread settings. Never filter a full row or rerun a producer.

   For every target require clean success and separate quote, prefix, cut,
   contradiction, same report, other count, second failed report, exit 37
   and forced-reader-zero at 37 refusals. Preserve the exact reason,
   producer/reader alternation, interleaved bytes, trailing newlines,
   displayed and retained file, independent statuses and stop point.
   Report quote, contradiction and second failed report individually for
   each of the seven prompt selections. Account for all 196 prior failures
   by task and case, including the canary. A missing predecessor or generic
   nonzero is insufficient. Compare equivalent parent inputs where available
   and label unmatched baseline evidence open.
5. Retain both real callers verify:storage-soko and verify:specialist-serve,
   the original whole-report integration obligations, the real owning
   gates and dependencies, and [CLI selection](cli-test-selection.md)
   and single-log acceptance. Keep real wrapper and group route checks,
   fresh or valid reusable evidence with intact logs, proof scans, controls,
   real vectors, replay against current consumers, CLI scenarios, loopback
   fixtures, mutants, package, artifact, check-mode, productivity, social,
   safety, independent review and final integration under coordinator
   ownership. Record exact revision, inputs, commands, flags, mode,
   per-case outcomes, final process exits and complete absolute log and
   report paths. Missing tools, timeout, partial logs or unverified
   semantics leave the gate open.

The connector-base real registry check at tests/connector_base/check.py
713–716 independently excludes social.odin, social_contract.odin and
social_registry_test.odin. The Docs production registry boundary and
reverse exclusions, untagged test edges, mixed worker ownership and the
Guides parent body failure remain with their owners. No allowance, tag,
count, guide, dependency, validation, scheduling or production change
belongs here. A synthetic traversal cannot establish a count-only cause
for a real body failure.

This is fixed command comparison and ordinary fixture testing. There is
no new Odin ownership boundary, state machine or exact algorithm. No new
formal obligation arises. A future state transition change needs its own
reviewed Quint invariant, simulation, model check and production replay.
A new verified calculation needs its Lean theorem and proof before code.
All existing bounds and independent controls remain in force.
