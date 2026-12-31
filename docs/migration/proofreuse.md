# Reusing native verification in Noko

A gate passes only when every original obligation has current evidence. One
invocation can discharge several obligations. A proof cannot discharge a
vector comparison, a simulation cannot discharge verification or refutation,
and a model pass says nothing about today's Odin consumer.

## Dispatch once

1. Extend `scripts/migration/formal.py` with a group entry and a small adjacent
   table mapping stable gate names to ordered requests. Keep its individual
   CLI, selected Raven pin and preview expiry. Record each original command,
   expected exit and output checks, inputs, products and owner. Classify it
   as a Raven part or a direct operation before execution. Inventory mise
   bodies, shell functions, Python argv factories, loops and generated
   commands, including existing formal prefixes. Route at the call site,
   once, retaining cwd, environment, stdin, pipes and failure propagation.
   Do not intercept PATH globally or rewrite scheduler or validation code.
2. Each gate requests its own compatible paths, standalone and in integration.
   Union paths within one request per project before its consumers run.
   Deduplicate identical requirements only. From the project root use the
   selected binary's `verify --list PATH...` to reconcile every part,
   variant, freshness check, dependency, import and exclusion, then one
   `verify --jobs 1 PATH...` for that scope. Reject empty, unresolved,
   unexpected, ambiguous or unsupported results. Listing supplies no pass.
   A direct-only gate makes no group request.
3. Put the single full-project request (`--list .` then `--jobs 1 .` through
   the same dispatcher) in the existing `[tasks.test]` **run body**, after
   dependencies and alongside the explicit serial starter. Keep the dependency
   graph unchanged. In ordinary mise the dependencies have already run.
   In `completion.py:final_candidate`, `run_checks.py:complete` selects the
   integration checks, each with private settings and `--skip-deps`. Only
   after a successful round does the coordinator run the body with
   `mise run --jobs 1 --skip-deps test`. Neither route needs a new task,
   sibling ordering, shared HOME or a receipt passed by the scheduler.
   Independent requests share only validated evidence under locks. A gate
   never waits for a future project pass. The body performs current project
   discovery even on a warm checkout. It must propagate project failure.
   The existing dependency results and the body must all pass for final
   acceptance. Running the body alone cannot certify the independent gates
   or direct exclusions. Preserve generated contracts, candidate checks
   and all gate-specific controls. No per-file prove loop after the project.
4. Preserve the legacy four-step check explicitly as `verify --starter`
   wherever mise's bare verify relied on starter behavior, including the
   serial test entry. Keep its build prerequisites, negative suite, IR
   extractions and olean checks. Adding root `raven.json` changes bare verify
   semantics. Coordinate that landing with the inventory owner. Preserve
   the four specific
   unresolved diagnostics in `tests/native_raven/bootstrap.py` on an isolated
   unconfigured fixture and require complete reviewed coverage on configured
   Noko. Until then only resolved scoped groups can pass. Final stays open.

Raven owns its part store and compiled imports. Let project selection reuse
scoped passes through that store. Never edit it, manufacture hits or equate
a cached group summary with current discovery. Record the actual ran/reused
counts and part labels from the complete invocation. Require exit zero and
all required parts passed with zero failed, blocked and unresolved. Reconcile
every reasoned exclusion with its separately executed gate. Never retry a
failed group as individual commands. Keep mandatory fresh release and hosted
CI semantics, including direct operations. Ordinary final integration uses
the same keys as exploration and issues new acceptance receipts for the
checked and reviewed commit only.

## Decide compatibility by observable behavior

- Group ordinary Lean proofs only when the resolved module root, warnings
  policy, kernel replay and full import and axiom audits match. Use version
  1 `lean.PATH.root` where necessary. Convert direct mise calls for
  `Intent.lean` and `Authority.lean` and equivalent Python and shell calls
  through the same dispatcher. Retain all theorem lists and forbidden-word
  scans. If a caller reads proof output (for example the `sorryAx` check in
  `tests/topic_policy/check.py`), require the actual matching transcript or
  keep that operation direct. Never feed a group summary to a parser.
- Extend the direct allowlist narrowly for pinned Lean evaluation and
  generated audits. Keep `lean --run` for Gmail upload (352 rows), and the
  concatenated runstore and runhost prompt programs (280 and 3466 rows).
  Capture the original stdout or combined stream as requested. Repeat the
  original filtering, counts and byte comparisons against each required
  current Odin mode. Keep service-manifest axiom inspection and storage
  `Axioms.lean` declaration checks independent of plain proof success.
  Keep intentionally invalid sources out of positive discovery with exact
  ownership. Always exercise `tests/negative.py` and storage proof mutants
  under their existing process owners. Require the original status and
  diagnostic predicates including file and location where checked. A crash,
  unrelated error or unexpected success cannot satisfy a control.
- Model owners use version 1 `models` entries for compatible simulation
  and named runs only. Follow the distinct match arrays for
  `odin/rich_codec/codec.qnt` and seed variants for `odin/markup/markup.qnt`
  in `emaki.json`. Use `gekko.json` for replay input and flag syntax only.
  Reject `verify`, `refute` and `engine` in every Noko model object, including
  array elements. Reject duplicate JSON keys. Before executing any selection
  (including dot and fresh), reject any listed Check, Refute or search
  setup such as a Java warm-up. As shown by `verify_config.odin` and
  `verify_steps.odin`, configured searches run automatically. There is no
  switch to suppress them. A simulation-only notice is expected.
- Keep each invariant search and required violation in the direct table
  under its original gate. For example, the mise search for
  `specs/counter.qnt` still requires `safe`. Preserve exact argument grouping,
  main, init, step, invariant, pattern, seed, sample, step and trace counts,
  witnesses and ordering. Expand loops including extra seeds. Preserve
  omitted defaults separately (simulation seed 12345, refutation seed 42)
  and any explicit refutation seed. Never convert simulation steps to a
  search bound. Use individual `formal.py` requests for native
  `raven quint verify` (automatic Veil with definedness) and
  `raven quint refute` (Rust first, require the named violation). Keep
  separately owned bounded checks and their controls intact. Inventory
  simulation and search on the same file as distinct obligations.
- Keep **all** mode-dependent replays direct in both modes, including
  their builds, trace generation where consumed directly, mutations and
  comparisons. For example, `tests/topic_policy/check.py` uses
  `check_modes.tool()` for clean and mutant builds and checks the retention
  failure and shrink. `tests/web_editor/check.py:receipt_evidence` uses
  `plain()`, exact witness sizes, seeded rows, the crossed-project fixture
  and a separate vectors invocation. The bootstrap receipt replay fixture
  demonstrates discovery and a narrower replay. It cannot replace this gate. Use the original
  Python or shell helper. Unset or empty selects one `-o:none`. With
  `ODIN_CHECK_RELEASE=1`, tool selects `-o:speed`, plain supplies no mode
  flag and matrices retain every selected entry. Reject invalid values.
  Bind the mode choice and effective flags to the consumer evidence.
- Raven Build always supplies `-o:none` and its IR attribute before adding
  flags (`verify_steps.odin`). Admit only builds identical in both policies.
  Reject additional `-o:` options in effective `RAVEN_ODIN_FLAGS`,
  `odin_flags` or replay flags before launch (check-modes rule R6).
  Never strip or override a requested mode. For automatically discovered
  direct programs and their fixtures use exact reasoned `skip` paths with
  named gate coverage. Keep required decoder, binding and extraction checks
  separately accounted for. Reject overlap in the expanded plan, including
  implicit builds or duplicate trace generation. If separation cannot be
  expressed, leave the inventory open.
- Group a replay only if its build flags and invocation accept Raven's
  per-model ITF arguments and sorted fixture batch. Declare all runtime
  inputs, using an empty list only for trace-only readers. Keep incompatible
  flags, multiple directories, custom argv, staged builds, exact reports,
  mutations and mode matrices in their original drivers. Use the existing
  simulation shim only for the Rust child of direct test/simulate. Restore
  checked traces and run the real consumer, counts and controls. Never key
  replay success on simulator inputs alone. Preserve package boundaries,
  borrowing lifetimes, fatal memory checks, safety and check-mode gates.

## Evidence and recovery

Keep one versioned SHA-256 record per operation, independent of group order
and enclosing scope. Key on the part command, recording the group selection
separately. Hash canonical structured data with ordered argv,
actual executable and subcommand, cwd, stream policy, stdin, expectation,
limits, engine, effective settings and relevant environment including search
paths, loader, locale and tool overrides. Include Raven revision and binary,
resolved tool versions and bytes including evaluator, solver and installed
dependencies, config, driver and validator logic, source and transitive
imports, resolved roots, objects, generated bytes, templates, fixtures and
explicit inputs. Include consumer, imports, loads, compiler and flags for
replay. Record logical and resolved paths and content, including directory
membership. Replace regex-only import guesses with complete resolver evidence
or conservative hashes of all applicable source and object roots. Unknown
runtime reads forbid reuse. Normalize only proven interchangeable private
destinations and byte-checked captures, retaining filenames, import resolution
and path-sensitive diagnostics. Keep the actual argv in the attempt log.

### Binding a native pass to a log

Use the existing key locks and atomic index replacement. For a group take
a checkout project lock before discovery. Acquire operation locks in stable
key order after listing and hold all locks through publication. Use the same lock order on every path.
Recompute after waiting, under lock and after execution. Reject drift.
Keep direct and grouped ownership disjoint.

1. Keep an immutable attempt for the complete Raven invocation. Index each
   uniquely identified **executed** pass by its Noko operation key. Point
   to the attempt, exact list and execution records, variant, dependency
   keys, effective command, aggregate exit and full captured group log with
   its digest. Publish only after the entire group passes. The log is the
   original Raven transcript for that group. `verify-store/v1` holds records,
   input descriptions and optional products or oleans, with no passing child
   transcripts. Never invent child statuses, log paths or output.
2. For a reused part require both the current successful group record and
   an independently validated executed origin under the identical key.
   Recheck the origin manifest, inventory, successful verdict, complete log
   and required product digests. Link directly to that origin. A reuse
   transcript cannot become an origin. If only aggregate reuse counts are
   available, zero reused establishes execution for the successful plan.
   With mixed counts require valid prior origins for every possibly reused
   part and mint no new origins for ambiguous rows. Never infer execution
   from list predictions, timings or order. Reject inconsistent counts.
3. Before an ordinary run, compare the list's reuse candidates with those
   origins. Include unresolved gaps recorded on the preceding attempt. If
   reporting is aggregate only and a mix of hits and executions is possible,
   include every part without a valid origin. For a hit lacking evidence
   (including out-of-band passes or a lost log), plan repair by **path**,
   never by store entry.
   Union the smallest selectable source paths covering the gaps, list that
   selection and enumerate its entire closure including sibling variants
   and imports. Require every member to be within the requested reviewed
   group and safe to repeat. Record the reason and full expansion. Execute
   one `verify --fresh --jobs 1 PATH...` for that closure, requiring no
   reuse. This deliberately reruns all its members. Retain unaffected
   origins outside it. If it equals the request, use fresh on the original
   selection as the single group run. Otherwise re-list and run the original
   scope once normally, checking the repaired origins. Never silently widen
   repair to dot. No store inspection, copying, deletion or selective
   eviction. A damaged group log affects every origin relying on it.
4. If a hit without evidence first appears during execution, fail closed
   and record the affected paths for the next preflight. Likewise record
   the ambiguous set if mixed reporting prevents proving a new execution.
   No retry within a failed invocation. Unrepresentable closure, failed
   repair, drift or missing evidence leaves the gate open. Mandatory fresh
   runs execute the whole requested plan directly with zero reuse and
   bypass direct pass hits too. Set `--fresh` for release and hosted CI
   and honor `RAVEN_VERIFY_FRESH=1`. Freshness never resets search history.

Persist immutable attempts with times, final status or signal, cleanup result,
complete log paths, lengths and hashes, and a manifest of products. Preserve
separate stdout and stderr or original merged order on direct runs and hits.
Send bookkeeping to a sidecar outside parsed streams. Publish only after EOF,
reaping and successful close. Verify every digest before use. Restore only
unique safe regular names into empty private targets with exclusive creation,
checking exact counts and bytes before exposure. Missing, corrupt, partial
or failed evidence cannot pass. Repair ordinary misses through the owner.

The coordinator owns both global heavy slots across checkouts. Use one
worker per granted slot, long jobs last. Require ready from
`raven veil install --check` without installation or cleanup. Enforce 180 s
wall time per search. Raven's CPU plus elapsed time report is insufficient.
Keep searches direct under the existing watchdog. Use a durable search
record under the shared evidence authority, locked by semantic search inputs
and limits independently of pass indices, scratch paths, wrappers, scope
and freshness. Consult it before launch and persist no verdict (124 or 3)
or kill (-9 or 137) before releasing the lock. Reserve the single exclusive
retry durably before launching it through `budget(True)`. An interrupted
attempt with unknown outcome stays open. Missing pass logs cannot grant
another search attempt after timeout or exhausted retry.
Never repeat a timed-out search unchanged. Retry a system kill once alone.
Missing engine, interruption or no verdict leaves the gate open. Only a
named native
no-verdict case may use separately justified Java with recorded reason and
teardown. Leave local_quint migration to its owner. Preserve private run
directories resolved before HOME changes, traces and binaries under
`.raven`, signal cleanup, descendant termination and waits on every path.

## Acceptance for the coordinator

For later private offline checks extend `scripts/migration/test_formal.py`
using its patched runner and budget recorder. Resolve the Odin build root
before changing HOME, create a private run directory there and redirect
HOME, TMPDIR, TMP, TEMP, slot locks and evidence there. Use a fixture checkout
with its own Raven output, fake tools, logs and traces. Reject unexpected
processes. Exercise the production dispatcher with recorded list and run
streams, synthetic files and controlled statuses. Clean only that run.

- Read the actual mise table and compute `complete` and `closure` without
  launching tasks. Assert all test dependencies covered. Model standalone,
  reversed overlapping gates in separate homes, concurrent identical
  requests and the final body after successful checks. Assert scoped argv,
  one dot run only in the body, explicit serial starter, no sibling handoff,
  no duplicate direct launches and failure propagation.
- Inject forbidden keys in later variants and a surprise search in list
  output. Require zero group executions. Exercise direct success, wrong
  violation, readiness failure, timeout then changed wrapper and fresh scope,
  and two kills. Assert no unchanged timeout relaunch and budget sequence
  shared then exclusive for kills, including restart after the retry.
- Record a cold scoped execution then a warm dot hit. Remove or truncate
  the origin log, simulate an external hit and check the exact fresh path
  union including two variants and a dependency. Assert no unrelated fresh
  work. Reject unexpected hits, ambiguous mixed counts without origins,
  unsafe closure, failed repair and reuse during mandatory fresh execution.
- Record both helper forms for unset, empty, release and invalid settings.
  Assert exact direct build argv and mode counts, distinct consumer keys,
  retained mutant and vector calls and rejection of duplicate mode flags.

Compare expanded old and new obligations in both directions. Exercise
changed imports, flags, tools,
templates, seeds, missing variants, mixed group failure, drift, corrupt logs
and traces, output parity, wrong diagnostics, timeout persistence and the
single isolated retry. Change only Odin and require current replay against
unchanged model evidence. Preserve native bootstrap, slot, feature, safety,
package, mutation and integration tests. The coordinator records real cold,
warm and selective invalidation evidence and the final complete suite with
exit statuses and full log paths. This design claims no execution verdict.
