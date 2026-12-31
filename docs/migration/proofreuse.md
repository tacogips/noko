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
2. For a standalone gate select the union of its compatible paths. For a
   combined scope union requests before starting consumers. From each project
   root use the selected binary's `verify --list PATH...` to reconcile the
   expected parts and dependencies, then **one** `verify --jobs 1 PATH...`.
   Use `.` for the complete project. Deduplicate identical requirements only.
   Require the exact expected inventory including variants, freshness checks
   and imports. Reject empty, unresolved, unexpected exclusions, ambiguous
   results or unsupported output. Listing alone supplies no pass.
3. Give the final task a common project prerequisite after native setup,
   ordered before all consuming gates. Have the coordinator pass its immutable
   receipt to children. Each child checks membership and current inputs,
   reads the matching evidence and runs remaining checks. A standalone child
   without that context requests its own scope. Fail a stale final context.
   Never infer coverage from a parent name, environment flag or exit alone.
   Keep all task dependencies, generated gate contracts and independent
   checks. No per-file prove loop after project verification.
4. Preserve the legacy four-step check explicitly as `verify --starter`
   wherever mise's bare verify relied on starter behavior, including the
   serial test entry. Keep its build prerequisites, negative suite, IR
   extractions and olean checks. Give project verification its own explicit
   target. Adding root `raven.json` changes bare verify semantics. Coordinate
   that landing with the inventory owner. Preserve the four specific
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
- Model owners supply the version 1 mappings. Follow `emaki.json` arrays
  for distinct runs, matches and seeds, and `gekko.json` for named verify,
  refute and replay flags. Preserve every main, init, step, invariant,
  pattern, seed, sample, step and trace count, witness and ordering constraint.
  Expand loops including extra seeds. Explicit seed also affects refutation.
  Keep separate requests where defaults differ. Never translate simulation
  steps to verification `--max-steps`. Use automatic Veil with definedness
  and Rust-first refutation. Require the named violation for each refute.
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
and containing scope. Hash canonical structured data with ordered argv,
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

Use the existing key lock and atomic index replacement. Recompute under lock,
after waiting and after execution. Reject drift. Link each grouped request
to its exact inventory entry, config variant, command, group exit and full
log. Distinguish aggregate exit from individual verdicts. Never invent child
statuses. Require a retained original matching pass and intact logs for
reported reuse. If missing, invalidate only affected evidence and request
scoped fresh repair before accepting it. Never treat an unverified native
hit as repair. Keep direct and grouped ownership disjoint.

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
Keep searches direct under the existing watchdog unless native per-search
enforcement and attribution are available. Persist timeout and kill history
by search inputs and limits across scopes, wrappers and fresh runs. Never
repeat a timed-out search unchanged. Retry a system kill once alone. Missing
engine, interruption or no verdict leaves the gate open. Only a named native
no-verdict case may use separately justified Java with recorded reason and
teardown. Leave local_quint migration to its owner. Preserve private run
directories resolved before HOME changes, traces and binaries under
`.raven`, signal cleanup, descendant termination and waits on every path.

## Acceptance for the coordinator

Extend `scripts/migration/test_formal.py` with recording doubles and isolated
fixtures. Assert one group per project, overlapping gates and concurrent
requests sharing work, scoped then final reuse, explicit starter and fresh
behavior, and zero duplicate direct launches. Compare expanded old and new
obligations in both directions. Exercise changed imports, flags, tools,
templates, seeds, missing variants, mixed group failure, drift, corrupt logs
and traces, output parity, wrong diagnostics, timeout persistence and the
single isolated retry. Change only Odin and require current replay against
unchanged model evidence. Preserve native bootstrap, slot, feature, safety,
package, mutation and integration tests. The coordinator records real cold,
warm and selective invalidation evidence and the final complete suite with
exit statuses and full log paths. This design claims no execution verdict.
