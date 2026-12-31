# Native bounded verification for the four local Quint suites

## Acceptance boundary

Keep the four mise tasks and their dependencies. Change the default dispatch in
`scripts/local_quint.py`, preserving `verify(model, invariant, depth, expect,
work_root, evidence, step, sink=...)`, return records and `LocalQuintError.records`.
Pass explicit init, step and required artifact metadata from searchindex
`prove_model`. Keep its argv builders for fallback. Never infer intent by
executing an arbitrary builder. Remove the four task-level Java selections
only together with the offline staging contract below. Native success must
work without Java or Apalache. Leave production, vendor, scheduling and
validation tools untouched.

Require exactly one accepted outcome per row member, keyed by suite, source
digest, actions, depth, property and polarity. Preserve original step labels.
The three search drivers are `tests/{retrieval,searchcli,searchindex}/check.py`
with respective `odin/<package>/model.qnt` sources. Collection uses
`tests/web_fetch/collection_verify.py` and `odin/connectors/webcollect/collect.qnt`.

| Task | Required holds | Required violations (one witness each) |
| --- | --- | --- |
| verify:retrieval | quint-depth8 safe | neverPublish, neverReturn, neverRevoked, neverInterrupted, neverStale |
| verify:search-operator | quint-depth8 safe | neverPublish, neverBoth, neverBusy, neverDenied, neverStale, neverSource, neverInterrupted |
| verify:search-index | quint-induction-base inductive at 0 from init, quint-induction-step inductive at 1 from anywhere | quint-induction-control inductive at 1 from anywhere on weak.qnt |
| verify:web-fetch | quint-bounded safe | none |

That gives 6 + 8 + 3 + 1 obligations. Retrieval and CLI use
`quint-reach-<goal>`. Except for induction all use init, step and depth 8.
Compare against the old full-output judge on preserved historical attempts.
Java safe required exit 0 and one exact no-violation report. Reachable required
exit 1, ordered violation and exact failed name, counterexample message and
states. Compare semantic outcomes, bounds and witness validity per key, allowing
different paths and state counts. Record old revision, command, exit and log
alongside new evidence and mark missing or incomparable history explicitly.
Never regenerate history with Java. A disagreement blocks migration.

[Historical search-index measurements](noko-p3-sessions.md) include a depth-8
task timeout at 1800 s, a 161 s solver base, 498 s step (293 s alone) and
225 s control. These are cost observations only. Preserve the reviewed induction
replacement. Step overwrites previous, input and status and clears or recomputes
visibility. Projection retains the other safety inputs. At most one increasing
generation is allocated per step and removal keeps order, so the ordered subset
of IDs 1 through 9 covers predecessors through step seven. Revisit this argument
if those reads or writes change. Keep all arbitrary Int tuples, frame constraints
and full step choices. Enumeration may be undecided for anywhere. Never cap Int,
replace the base with simulation or infer unbounded safety.

## One plan, exact depths

Following the models entries in the Emaki and Gekko references, plan once from
the suite declarations. Consume matching authoritative evidence first. Group
remaining holds with identical source closure, main, actions, depth and options
in one automatic verify with `--invariants P Q`. Require coverage of the whole
list. Use individual refute for each named negative. These four sources have
only singleton positive groups today. Different initializers and mutations
cannot share a checker. Do not add a second project sweep or repeat a covered
member directly. Direct checks supply only missing obligations, required
artifacts or independent execution tests.

Stage a private copy of each source and relative imports in a separate tree
under the run. Generate a sibling harness per source and bound, importing
`model.* from "./model"` (collection uses `collect.* from "./collect"`, weak
uses `model.* from "./weak"`). Retrieval, searchcli and searchindex export
`pure def advance`. Reserve the three fresh names below and reject collisions
with imported declarations. For retrieval generate this bounded.qnt.

```quint
module bounded {
  import model.* from "./model"
  var bounded_used: int
  action bounded_init = all { init, bounded_used' = 0 }
  action bounded_step = all { bounded_used < 8, step, bounded_used' = bounded_used + 1 }
}
```

Substitute the row's initializer and literal depth, including zero. Check the
imported predicate at initialization and every successor. Each original prefix
of length k up to D lifts uniquely with bounded_used = k and projects unchanged.
No outgoing transition is required at the bound. Preserve every nondeterministic
choice. Typecheck original and generated sources. Keep harness traces separate
from original replay inputs.

The coordinator uses the selected Raven through
`python3 -B scripts/migration/formal.py --seconds 180` followed by one argv
below, or the equivalent direct API. H denotes the absolute harness path,
P the exact declared name and D the positive refutation depth.

```text
raven quint check H
raven quint verify H --main bounded --init bounded_init --step bounded_step --invariant P
raven quint refute H P --main bounded --init bounded_init --step bounded_step --seed 42 --sim-samples 20000 --sim-steps D
```

Require successful `raven veil install --check` with ready before native search.
Missing tools leave the gate open. Never install or clean. Automatic verify
includes definedness. Explicit backend veil bypasses it and verify --max-steps
selects Java. Refute searches Rust first then Veil on a miss. The harness binds
both engines, since sim-steps alone leaves Veil unrestricted.

Judge complete unmixed stdout and stderr after process exit and cleanup. Require
one matching final Raven result on stdout, consistent engine diagnostics,
positive explored count where reported, Rust seed for a simulator witness and
no conflicting result, partial operator error, crash or infrastructure failure.
Verify accepts exit 0 with `holds P: veil, N states`. Refute accepts exit 0
with violated P and actual ordered states from Rust or Veil. Require initial
`bounded_used = 0` and consecutive increments, last `bounded_used` at most D, and the named
violation at the endpoint. Count transitions from the witness, never from
explored totals. Exit 1 is a contrary verdict, 2 usage/configuration, 3 no
verdict. Reject malformed, missing, duplicate, truncated or mismatched evidence
even on zero. Pin parsing fixtures to actual selected Raven transcripts before
acceptance. A simulator miss alone proves nothing.

For the control require exactly one deletion of
` and (s.head.exists implies s.head.gen != s.sh.gen)` from framedState.
Automatic refute has no out-itf switch. Losslessly decode its actual two states
into `induction-control.itf.json` with the original variable schema, stripping
only `bounded_used` and retaining exact integers. Validate round-trip against both
states. Preserve the existing checks for init, Ok, prev == cur, existing head,
active shadow and equal generations. If the engine cannot emit lossless states,
require a separate genuine weak-model Rust witness via
`quint run H --main bounded --init bounded_init --step bounded_step --backend rust --invariant inductive --seed 42 --max-steps 1 --max-samples 20000 --out-itf FILE`
with named violation, exit 1 and the same checks. Missing required evidence
after a decisive verdict blocks acceptance. Never synthesize a frame.

## Evidence and process ownership

Agree this interface with the formal owner before wiring callers. Expose
`formal.execute_case(case, *, work_root, evidence, on_attempt)` returning the
terminal row and all attempt references. Case carries logical source tree,
actual argv, expectation, bound, requested outputs, limit and fallback reason.
Extend the existing locked execute path with a supervised runner and a typed
judge before publishing success. Current execute merges streams, accepts zero
alone and only bundles zero-exit traces. Preserve raw status separately from
accepted outcome, including required exit-1 Rust traces and Java negatives.
Keep CLI defaults strict. No suite cache, scraping report output or manually
writing formal indexes.

* Use selected_raven, sources, fingerprint and the existing store. Include
  transitive bytes, original and mutated inputs, harness, generator and judge
  versions, actions, expectation, options, seed, limits, relevant environment,
  tool versions and digests, Veil identity and Raven commit. Normalize only
  private staging prefixes and ephemeral endpoints, keeping actual argv.
  Recheck inputs before and after. Atomically publish after validating outputs.
  Reuse only identical accepted entries with intact complete logs and artifact
  hashes. Restore exclusively and rejudge. Retain timeout and retry history
  across scratch names and restarts. Recheck stale or failed evidence subject
  to the search limits.
* Preserve every attempt, including failures before raising, in sink,
  `<step>.attempts.json`, exclusive `<step>-attemptN.log` and existing summaries.
  Keep all fields including timing, cwd, timeout, launch error and verdict.
  Use null endpoint for native. Add engine, seed, state count, witness depth,
  formal key, reuse, final exit or signal, complete log paths and hashes,
  cleanup status and artifact references. Retain separate streams and combined
  log. Preserve web-collection-evidence logs, attempts and traces before scratch
  teardown, including failure diagnostics. Never overwrite historical runs.
* Coordinator owns two heavy slots globally across checkouts, long jobs last.
  Serialize nested work in one inherited slot, including searchindex proof
  versus builds and simulations. In searchindex join the outer proof job
  before other heavy work and run its three inner jobs serially. An inherited
  slot flag cannot authorize fan-out. Use 180 s for every native search and
  ordinary fallback. Never repeat a timeout, even via regrouping.
  Record it as undecided. Retry a confirmed system kill once alone after
  releasing parent locks, never upgrade an inherited shared lock in place.
  Preserve both attempts. Cancellation or timeout cleanup is no system retry.
* Keep absolute sources, private fresh cwd inside RAVEN_RUN_DIR, exclusive
  outputs, argv without shell and existing stop_on_signal around workers.
  Resolve odin_paths before HOME changes, isolate TMPDIR/TMP/TEMP and remove
  only owned scratch. On success, exception, timeout, INT, TERM or HUP prevent
  further launches on cancellation, drain logs, terminate lingering owned
  groups, escalate TERM to KILL, wait for group disappearance and reap leaders.
  Preserve signal status. Failed cleanup or log close blocks success.
* Only a documented genuine native no verdict (exit 3 or timeout) permits
  coordinator authorization for that single source, property and bound.
  Link the reason and native log. Run existing build_argv on the original or
  weak source with exact depth, anywhere and control out-itf as applicable.
  Keep English locale, fresh nondefault OS-assigned loopback endpoint, launch
  and PID evidence, fresh nonempty _apalache-out, strict classify and one
  fresh-port retry only on unambiguous pre-result bind conflict. Tear down
  immediately. Report fallback separately, leaving native undecided.
  Never use Java for readiness, disagreement, bad evidence or a whole suite.

## Mandatory overlap check

`run_checks.py` holds one of two slots until the mise task exits. In
`tests/searchindex/check.py` keep `parallel-quint-supervisor` with `--cheap`,
following `tests/retrieval/check.py`. After task slots have been released,
require a separate foreground `python -B tests/retrieval/test_parallel_quint.py`
without `--cheap` under the coordinator's private run environment. Require its
complete log, exit zero and live overlap evidence for the same revision before
accepting search-index. A cheap pass alone leaves the gate open.

Enter RealParallelVerification with no inherited slot or heavy lock. Before
starting either worker serialize pair reservations across checkouts with an
exclusive advisory lock on `overlap.lock` in the resolved global slot directory.
Only pair callers take this lock, always before either slot. Use the existing
`take_slot(control)` twice, then take the shared `heavy_lock()`. Give each
worker one distinct held reservation through the supervised API, with no
further budget acquisition. Use unique execution keys so neither waits on a
suite cache lock. Release in reverse order after both workers and children
join. Bound and cancel waits, unwind partial acquisitions and abort the
barrier on startup failure. Never enter this path from a single-slot task.

## Offline fallback and limits

`run_checks.py` snapshots the incoming Quint directory before HOME isolation.
Without a task Java entry it copies only `rust-evaluator-v*`. Keep that path
unchanged. For a run with fallback materials the coordinator supplies two
optional absolute inputs before isolation, `NOKO_APALACHE_DIST` pointing to
the exact installed `apalache-dist-*` directory for the pinned Quint release
and `NOKO_FALLBACK_JDK` to the Java home of the installed mise
`temurin-21.0.13.1+2.0.LTS` pin. Resolve from the original tool roots offline.
Pass these paths through the copied environment, separate from HOME and
QUINT_HOME. Their presence grants no permission. Do not probe them on native
dispatch or require them for a native pass.

Only after authorization validate both inputs against coordinator-recorded
installation identities and digests. Copy just that distribution under its
original basename into a fresh attempt-local `home/.quint`. Reject escaping
links, incomplete copies or version mismatches before launch. Set HOME to
that private home and QUINT_HOME to its .quint in the child environment.
Set JAVA_HOME to the verified JDK and prepend its bin to PATH, checking that
java resolves to its executable. Preserve the supervisor's English
JAVA_TOOL_OPTIONS and locale. Keep `build_argv` and its extensions unchanged.
Record both identities in evidence. Missing inputs leave the gate open.
Never download, use ambient Java or write to the source installations.

For the two depth-one `anywhere` cases only, the arbitrary Int tuples may
leave native enumeration undecided. Require separate authorization per case.
Use the following limits and reasons on the supervised fallback case, applying
the `formal.py --seconds` and nonblank `--reason` rule through the typed API.
The standalone CLI excludes raw `quint verify`. Keep that restriction.

| Authorized Apalache case | Seconds | Required reason from [the measurements](noko-p3-sessions.md) |
| --- | ---: | --- |
| quint-induction-step | 600 | Step took 293 s alone and 498 s under load. Allow startup and load margin. |
| quint-induction-control | 300 | Weak control took 225 s under load. Allow startup and load margin. |

Bind the limit and reason to the exact case and native attempt in the key
and log before launch. Override local_quint's 1800 s default explicitly.
Keep base at 180 s. A fallback timeout remains undecided with no further search.

## Coordinator acceptance

Run these checks offline in private scratch with synthetic inputs and no
external network. Typecheck the four staged originals, weak mutation and
all six harnesses (three depth-eight, base, step and control). Check action
selection and counter projection, including zero depth and a name collision
fixture. In an isolated two-slot fixture hold one task slot and verify cheap
completion without another acquisition. Release it and exercise competing
pair callers, cancellation after one reservation and full release on failure.
Keep the real global overlap run separate.

Exercise the isolated task environment with only the Rust evaluator staged.
Use fake launchers to inspect child argv, PATH, Java home and the exact private
distribution copy. Check native success with both optional inputs absent,
missing or mismatched fallback tools, unchanged parent environment and cleanup.
Capture supervisor deadlines with a fake clock. Reject a blank reason, an
extended native or base limit and transfer of a control authorization to step.
Fixtures cannot authorize or replace a real verdict.

Keep all existing task gates, Lean proofs, vectors, package checks, safety,
sanitizers, CLI and storage cases, fixed regressions, targeted failures,
shrinks and clean reruns. Preserve Rust _run$ tests and ITF file checks.
Retrieval and CLI retain at least 10 and 14 named traces respectively and
one safe sample of 30 steps for each seed 1 through 20. Searchindex retains
22 plus DIRECTED, terminal and legacy projection checks, seed 1 with 20 distinct
31-state inductive traces, and all eight GOALS via reachStep, seed 12345,
200000 samples, depth 8, named violations and 2–9 states replayed. Collection
retains the exact eight RUNS with seed 12345, one 30-step sample each for
12345, 379535 and 197731, stopped publication and reduced late-mutant checks.
Keep web authority independent. Replay current production lifecycle, ranking,
index policy and collection decisions from inputs alone against every expected
observation. Borrowed rows expire after replay. Formal reuse never certifies
Odin or replaces mutant execution.

Keep cheap and full tests in tests/retrieval/test_parallel_quint.py, including
eight concurrent fake callers, signal, bind, parser, wiring and run-directory
controls. Exercise legacy assertions with supervised fixtures and preserved
reports. Keep RealParallelVerification live with two fresh overlapping native
retrieval searches (safe and neverReturn), one attempt each, distinct groups,
cwd and logs, genuine holds and bounded violation, raw exits (0, 0), no
endpoint or project output growth. Record this independent concurrency test
under its own execution purpose, never satisfy overlap by cache hits. Preserve
the original Java-specific exit, endpoint and scratch assertions for fallback
fixtures. Add rejection cases for wrong goal, depth D+1, corrupt control,
wrong initializer, missing log, mixed engines, timeout reentry, second kill
and illegal fallback. Demonstrate cache invalidation on import and option
changes. Require complete coordinator logs and final statuses for all four
tasks and comparison rows. Leave safety and full stage-four integration to
the coordinator. This contract records no execution verdict.
