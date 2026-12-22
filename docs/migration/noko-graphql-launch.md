# R6 authenticated workflow launch

First design only. Implementation requires explicit approval from read-only
design review. Verification remains open. Apply [R1 and R6](runtime.md),
[service entry](service.md#entry) and the [runtime listener](graphql-runtime.md).
Scope ends at one durable create and its synchronous run report.

## Operator and client

Add a Darwin sibling with this spelling.

    noko workflow serve --launch N --store ROOT --once [--max-steps K] [--deadline-ms D] [GRANT] FILE
    noko workflow serve --launch --help

Keep any-position catalog precedence. Match only a leading --launch.
Reuse runhost.parse_request for the equivalent workflow run --store ROOT
--run-id N suffix. Require a canonical positive decimal u64 and absolute
canonical private local paths. Accept only existing durable run grants with
explicit launcher consent. Keep their grouping, bounds and exclusions.
Use no ambient defaults for authority. Reject mixed modes, duplicate flags,
bad numbers and extra operands with exit 2 before stdin or IO. Help exits
0 offline. Append noko.workflow.serve.launch to discovery in its own group.
Describe writes, possible agent execution, consent, limits, token, example
and recovery. Preserve existing IDs, ordinals, text and dispatch including
file flowapi, catalog, runtime, diff, work, control, model and events.

    mutation { launchWorkflow(runId: "7") { sessionId revision waiting cause } }

The pinned gql.mount in vendor/odin-graphql rejects any schema with no query
roots as No_Query_Roots. Dependency gitlinks stay unchanged. Declare exactly
one sentinel query root named launchUnavailable of type Boolean. It is not
callable. Its sole purpose is to satisfy mount. The authorize hook denies
every .Query operation before resolution and before any argument or cost
work, with the same fixed redacted rejection as other denied operations.
Its resolver also returns .Failed as defense in depth and never touches
host state, the right or the runhost. Documents, discovery and error text
never promise it and the operator help never names it. launchWorkflow is the
sole authorized root. It is the only field that can consume a right.
Reject any operation naming the sentinel, including inside a mutation
selection, an alias, a fragment or a mixed document.

Require runId as a String equality assertion against N. Always execute the
frozen request. No other arguments or roots. No client path, source, budget,
identity, route, provider, model, grant, answer or override. Return a non-null
object with non-null decimal strings sessionId and revision, Boolean waiting
and nullable CLI cause string. Only project a confirmed matching runhost
View_Report with either a pending question and null cause or a terminal
cause and false waiting. Preserve failed terminal causes even on nonzero
run exit. Exclude question contents, outputs, paths, grants and diagnostics.

## Publication and dispatch

1. In odin/cmd/noko reuse the one-shot clock, signals and stdin discipline.
   Arm the 60 second lifetime and 61 second hard alarm before blocking.
   Require exactly 64 lowercase hex bytes, LF and EOF from non-tty stdin.
   Use a fresh synthetic bearer per test listener. Never put it in argv.
2. Before bind, prepare a read-only intent inside odin/runhost. Walk ROOT
   with walk_root. Require definite absence of both the hex run entry and
   its h- companion. Reject even partial, inaccessible or corrupt entries.
   Pin root device and inode. Walk FILE without following links. Require a
   private owned local parent and regular single-link owner-only file with
   no extended grants. Check metadata, name and size around a bounded read.
   Hold the descriptors and exact owned bytes through dispatch.
3. Share validate_request, admit_or_question and execute_run preflight.
   Bind N, paths and identities, source bytes and digest, plan revision and
   instance, policy inputs, requested steps, effective steps and deadline.
   Use min(K, max_issues) for compiled plans. Keep K and the existing
   unpinned binding format for legacy questions. Bind defaults after parsing.
   Let runhost sample boot and start at execution and derive the actual
   policy and header there. Never manufacture a future policy digest.
   Require exact agent consent and caller scope. Validate the complete
   allowed route set including unused profiles, default, model, executable
   identity and content, workdir and private roots. Check actual readiness
   and policy before publication. Reject missing, unnecessary, ambiguous,
   unready or unsupported grants. No probing by starting a driver.
4. Mount only a prepared intent. Verify transport.listen(0) on IPv4
   loopback. Announce only http://127.0.0.1:PORT/graphql and LF. Publish
   one right scoped to this host generation and intent on successful
   announcement. Spend the single attempt before serving even on disconnect.
   Require one exact Host and one Authorization bearer by full-length
   comparison. Return 401 for failed identification. Reject Origin and
   browser preflight. Bind the principal to this host's private object.
5. Use pinned odin-graphql transport.serve_one_with_executor and
   execute_single_json. Keep flowapi.service_limits with one root, 32 KiB
   body, 8 KiB document and 64 KiB response. Require one included mutation
   occurrence. Validate the full document, expansions, variables, types,
   selection and costs before resolution. Reject aliases, repeated or mixed
   roots, extra operations and any use of the sentinel query root. Check
   at mount that the schema has exactly the sentinel query root and the one
   mutation root. Check exact principal, generation, scope,
   kind, field and canonical ID again at the resolver. Never derive a
   permission from request data.
6. Rewalk and compare all pins and fresh admission before dispatch.
   Reject replacement even with identical bytes and byte changes even with
   identical semantics. Pass the checked snapshot into the shared durable
   execute path. Never reopen unchecked argv for execution. Under the
   ordinary runstore owner, verify the same root, both absences, source,
   complete grant equality, readiness and live authority immediately before
   make_host_dir. Consume the right once at this final decision. Keep the
   owner through create and execution. Never close a duplicate descriptor
   that could drop a live lock. Preserve binding, coordinator, Dispatch
   commit and fresh per-worker rights. A workflow start may issue many steps.
   No CLI subprocess, inspection plan, independent writer or resume fallback.

## Checked invariant and failure

Use a small import-free odin/launchgate for the production decision and
replay. Keep OS handles, plan and grant validation in runhost and HTTP in
cmd/noko. Compare frozen and observed records in production. Feed measured
facts to the gate. No caller-supplied allow bit. Keep raw authority and
constructors for prepared host state private.

Track prepared, published, borrowed, admitted, committed, invalidated and
settled states per listener. Commit means permission to attempt create.
Durable creation still requires the runhost claim. Only a live published
right with the exact authenticated borrow, matching intent, current owner
and unused ID can commit. A refusal cannot create. Stop, observed disconnect,
expiry, drift or lost authority before commit invalidate the right forever.
Serialize invalidation and commit at the last check. Once committed, failure,
late invalidation, lost reply and restart cannot restore that right. Two
hosts may publish. For one root and ID only one can win creation while
the owner excludes competitors and either entry permanently blocks reuse.
Assume retained store entries and cooperative local ownership. No guarantee
against hostile filesystem races or deletion of history.

Startup failure exits 1 without a usable endpoint. Keep runtime transport
exit rules and timeout 124. Use fixed redacted errors. Resolver rejection,
unconfirmed persistence or cleanup failure yields RESOLVER and null data
when a reply is possible. Never promise rollback after commit. Preserve
partial entries and uncertain results. Inspect through workflow status and
session status before further action. Never retry on response loss.

Keep one signal owner. Compose the host stop and remaining lifetime with
runhost cancellation without resetting the alarm or changing stored D.
Stop new issues, drain and join workers before freeing their inputs.
Use scoped allocator cleanup from the first acquisition. Release the pool,
owner with its token, locks, plan, pins and descriptors on every orderly
path including partial preparation and failed create. Keep principal and
schema stable until the synchronous borrow ends. Copy result fields into
the response arena. Transport owns the response and accepted socket.
Close listener then service and wipe token and owned sensitive buffers.
Hard exit grants no further rights and counts no orderly releases.

## Acceptance and integration

Historical Rust a5e62e1 checked source admission and created owned state
transactionally. Its trusted launch test rejected empty owner, bot override
and unknown workflow, then reopened a completed two-execution snapshot.
Its controlled launch exposed an ID before completion. Regress missing
authority, forbidden override, missing source and premature success here.
An announcement or allocated ID alone proves no completion.

* Run fresh debug and -o:speed CLIs. Check exact offline help, root discovery,
  old routes and exit codes. Drive the advertised command through bounded
  stdin and actual authenticated TCP POST to its ephemeral URL. Compare
  independent equivalent workflow run fixtures with fresh CLI workflow
  status and session status --output json reads after exit. Compare ID,
  revision, cause, pending state, step charges, saved definition, instance,
  grant choice and clamped limit. Validate each time-dependent policy with
  its own clock inputs. Inspect persisted bindings where CLI omits fields.
* Exercise pure completion, K below and above the ceiling, step exhaustion,
  one granted local synthetic agent with counted prompt and route, denied
  agent, unused consent, unready executable and waiting question. Check
  malformed and duplicate keys, unsupported unreachable effects, limits,
  stale or wrong ID, existing complete and partial entries. Compare CLI
  refusals where shared. Assert stricter service prerequisites separately.
  Count resolver calls, create attempts, wins and actual peer starts.
  Precommit rejection leaves store and catalog names and bytes unchanged.
* After announcement edit, replace, truncate or unlink FILE, swap ROOT,
  change a grant or create the ID by CLI. Race two announced hosts and
  race CLI against HTTP. Require one winner, one recorded run and one
  peer start for a single-agent fixture. Reopen after lost response,
  interrupted create and committed Dispatch. Require no duplicate start.
* Test short, overlong and stalled stdin, missing EOF, wrong or duplicate
  headers, foreign principal, Origin, malformed framing and JSON, oversized
  input, alias and fragment amplification, invalid sibling, variables,
  a query of the sentinel root alone, inside a mutation and by alias or
  fragment (each rejected with zero resolver calls, no right spent, no
  create attempt and unchanged store, and a following valid launch still
  succeeds once), a mount check that the pinned engine accepts the schema,
  multiple operations, second connection and repeated resolver entry.
  Check prompt and token sentinels in responses and logs. Inject allocation,
  lock, sync, announcement and socket failures. Check timeout, stop, slow
  reader and disconnect on both sides of commit. Track allocator balance,
  descriptor counts, lock reacquisition, listener closure and child reaping.
* Run pinned Lean on an independent transition relation. Prove by induction
  that commit implies prior publication and exact live authority, earlier
  invalidation excludes commit and a retained claim permits at most one
  start across contenders. Prove the effective limit bounds for compiled
  plans. Include executable positive and refusal vectors. No admits or new
  axioms. Owner exclusion, observed equality and persistence are premises.
* Check Quint invariants and simulate with recorded Rust seeds. Require
  deterministic witnesses for success, denial, stale grant, both stop
  orders, two contenders, failed claim, crash, restart and release while
  borrowed. Record init and every action with all inputs. Replay ITF from
  an external consumer through the same production gate used at publication,
  admission, commit and settlement. Compare phase, generation, borrow,
  rights, reason, claim, starts and releases after every step. Never seed
  actuals from expectations. Require passing originals, targeted first
  divergences for ignored drift, commit after invalidation, bypassed owner
  and reused right, then clean passing reruns. Retain minimized regressions.
* Use deps.py and direct import checks for gate and replay isolation from
  host, store, GraphQL and providers. Check CLI reaches runhost, gate and
  pinned GraphQL. Keep flowapi independent of runhost. Compile external
  public consumers and require private access probes to fail as intended
  in both modes. Keep existing proofs, checks and dependency pins intact.

Use synthetic disposable data and local peers only. No operator files,
real credentials, live providers, UI or network beyond private loopback.
Resolve root with `python3 -B scripts/odin_paths.py` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for isolated HOME and temporary data.
Point TMPDIR, TMP and TEMP there. Separate binaries, traces and logs under
.raven. Clean only owned scratch after reaping. Fail on missing pinned
tools, fixtures, witnesses, incomplete logs or skipped checks.

After approval add verify:graphql-launch in mise.toml and include it in
test. The verification node owns the following foreground checks and
records each final exit status and complete log path against the revision.

    git diff --check HEAD
    mise run --jobs 1 verify:graphql-launch ::: verify:graphql-runtime

The coordinator runs `mise run test` on integrated sources. Keep independent
final review open until evidence is complete.

## Implementation status

Implemented and unverified until the gate runs. odin/launchgate with its tests,
Quint model, Lean proof, replay and mutants. runhost.launch_prepare and
launch_execute with the two Platform hooks. The cmd/noko launch host with the
sentinel query root. The native tests and tests/graphql_launch/check.py. The
verify:graphql-launch task is part of test.

Open. The discovery entry noko.workflow.serve.launch is not appended yet. It
needs the operator enum, group, pinned ordinal tests and the operator check
lists to change together. The runhost unit tests of launch_prepare and the
fault injection, descriptor and allocator balance cases are not written. The
acceptance script covers pure, granted agent, refusals, wrong id, sentinel,
changed source, Origin and duplicate Authorization headers, an unready grant,
a drifted executable and both race forms. Waiting question, step exhaustion and
stdin framing cases are still to add.

Later repair, unverified until the gate runs. The grant commitment now also
requires the grant working directory and home to be owned directories. The
unchanged check of the source file re-verifies the private owned parent
directory and the file mode, links and owner at dispatch time.

Review repairs, also unverified until the gate runs. The Origin header is
refused in launch_serve_identify. launch_before_create now re-derives the whole
grant commitment under the store owner, including the executable digest and
readiness, or the sealed profile manifest. launch_execute composes the host
lifetime and stop into Platform.signalled so a running step is cancelled and
drained before the 61 second alarm. The source stays pinned by inode, size and
digest and is re-read by path at the create decision. A held descriptor for the
source parent is not added yet.
