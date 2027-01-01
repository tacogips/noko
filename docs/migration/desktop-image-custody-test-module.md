# Private custody directed tests as a downstream module

## Decision and precedence

After independent approval, amend only the one-file rule and the location of directed
test invocations in [private custody](desktop-image-private-custody.md). That design
still governs every semantic and evidence obligation, including the same-file
product and proof, boundary ledger, negative controls and later production replay.
The implementation delta is exactly two tracked sources in
`tests/native_completion/services/`. No runtime, Odin API, ownership, configuration,
manifest, discovery tool, validator, scheduler, pin or other gate changes. This
introduces neither a state machine nor an exact algorithm. No additional invariant
or Lean theorem is due. The existing proof remains open.

* **C** is `delivery_custody.qnt`, module `delivery_custody`. Keep the original
  header through the newline ending `action witnessVeto = witnessDriver("Veto")`
  verbatim, then close the module with `}` and LF. No imports, runs or stubs.
* **T** is its new sibling `delivery_custody_cases.qnt`. Start with exactly
  the following two lines, then append the entire remaining original byte suffix
  (starting with the blank line before `action play`, including the original
  final brace and newline).

```quint
module delivery_custody_cases {
  import delivery_custody.* from "./delivery_custody"
```

This follows the sibling import in `tests/watchproof/delivery.qnt`. Use one
unqualified import without instantiation, overrides, local aliases or shadowing.
C owns the sole state. T exercises precisely that state. Neither a second module
in C nor a generated, filtered, staged subset or alternate proof input qualifies.
No changes to expressions, declaration order, comments, actions, stimuli, assertions,
monitors or script lengths. In particular the five directed control runs move,
while both drivers, all ten control actions, shared scripts, ordinary table and
all five deletion tables stay in C.

## Typed boundary and equivalence

C retains `var machine: Machine`, `Machine = Full(FullRow) | Local(Proof)`.
`FullRow` has `state: Store`, `last: Stimulus`, `result: str`,
`violations: Set[(str, str)]` and `dispatchError: bool`. `Proof` has `tag: Tag`,
`row: Cell`, `error: bool`. Store maps Tag to Cell, both triples of strings.
Stimulus has string fields op, edge, actor, handle, source, cause, shape, site,
selection, progress and target. Lane has string fields edge, parent, child,
slot and occupied. Preserve `full: FullRow`, `local: Proof`, both arms of
`val safe: bool`, `action useInput(i: Stimulus, deletion: str): bool` and
`noInput`. The nullary boolean actions are selected as `init` and `step`
(Full), `proofInit` and `proofStep` (Local), and `randomS` and `witnessS`
(Full with init) for S in Origin, Cloexec, Eof, Wait, Veto.

T owns exactly the following 21 helpers and 720 parameterless runs. Types below
describe the existing declarations without adding annotations.

| Qualifier and result | Names and argument types in order |
| --- | --- |
| pure val Set[str] | cleanupOps |
| pure val List[Request] | unwindTable, deathTable, deliveryTable |
| pure val List[Stimulus] | foreignDelivery |
| val bool | matched, sealedFailure, rejected, cleanLengths |
| pure def returning List[Stimulus] | splitMaximum(Lane), waitGapTrace(int), reusedAndStale(Lane), race(Lane, int, str) |
| pure def returning Stimulus | lateCancel(str, str) |
| pure def returning str | ending(Stimulus) |
| action returning bool | play(List[Stimulus], str), cleanupNext, cleanupTail, disrupted(List[Stimulus], Stimulus), disruption(int, Stimulus), racingGap(Lane, int, str) |

Use the following independent checks before accepting the move.

1. Freeze preimage commit `e3d627e182273237e1b4ef38210d9386bb2356b2`,
   blob `a924e807068e8f879935e791f5e454dceab4da31`, SHA-256
   `ac3278cfc00d50b978975503b819788d463cd44176947aaaf350b82d0f6ed60b`.
   Compare tracked bytes to that blob. Check the exact cut and both wrappers,
   then hash the concatenation of C without its new close and T without its
   two-line header in memory. Require byte equality and that original digest.
   Never execute the concatenation. Compare ordered declaration inventories
   (qualifier, name, signature, exact body hash, multiplicity) including all
   multiline continuations and interleaved helpers. Require identical ordered
   run names, 715 distinct `_run` and five distinct `_control`, each once.
2. In the supplied qwalk117 analysis, take the transitive expression dependencies
   of all runs minus those of the 15 entries above (including safe), excluding
   the runs themselves. This gives exactly the table. Require the same partition
   on resolved references, checking also types, constructors and **all** retained
   declarations, even those outside the entry closure. No retained reference can
   point downstream. Compare binding targets, ordered operands, multiplicities,
   inferred types and effects before and after, allowing only source locations,
   compiler IDs and the corresponding module ownership change. Check local
   binders and imported references against the original, including writes to
   machine. No capture, duplicate instance, unresolved edge or missing definition.
   Then C evaluates the identical init, choices, reducers and assertions, and
   induction over each unchanged test action sequence gives the same observations
   and expectations. Confirm with actual ITFs. A textual count alone cannot
   establish import resolution.
3. Record postcommit, blobs and raw SHA-256 by path. Require C's semantic source
   closure to be just C, T's to be T plus that exact C. Compare the resolved
   imported path and digest to the checked core at every stage, before and after
   execution. Reject redirects, stale copies or drift. Preserve the larger
   `formal.py` fingerprint too. `sources` follows literal imports,
   `source_inputs` also hashes sibling-tree Quint files, while automatic
   `search_identity` uses the actual import closure, arguments and seconds.
   T can invalidate pass evidence without granting a retry of a timed-out C.
   Finish and freeze both files before execution.

## Why this cut

The supplied iqcmp116 diagnosis (`diagnose-custody-verification-compile.json`)
locates a plausible cost before checking. Automatic Raven requires flattened
Quint JSON before its invariant and definedness checks. Quint 0.35.0 walks
definitions recursively before duplicate elimination, twice over modules.
Selecting main does not prune the source. The 606 direct disruption runs alone
expose at least 12,120 paths to requests per pass. Moving the suffix outside
the proof import graph removes that work from C. T may still be expensive.

`qwalk117.log` and `qwalk117.json` estimate one pass from qir114 ordinary
nonflattened IR SHA-256
`ccc67f28e9832a4fcafad80f798bbdec46b9b0adb0d21d5472da5954566d920f`.

| IR roots | Count | Definition visits | Expression visits |
| --- | ---: | ---: | ---: |
| Original | 950 | 410413890 | 2856939003 |
| Without runs alone | 230 | 6826199 | 47474491 |
| Proposed core | 209 | 4410739 | 30668574 |

Counts include compiler selectors `q::init`, `q::step`, `q::inv`. The 192
entry and 147 proof closure estimates are **not** proposed cuts. Compare
retained reference paths on like selectors before search, especially proofStep,
proofLedger, projected, written, resolverSafe and ordinaryTable. Do not rewrite
them. These estimates omit rewrites and comparisons, use ordinary selectors
and establish neither elapsed time nor a Veil verdict. No flatten flag,
precompiled input, explicit backend bypass or definedness waiver for verification.

## Coordinator evidence delta

Preserve these supplied baseline records once by key. `qsummary116.log` indexes
attempts, not additional executions. Resolve full keys, final statuses, original
complete stream paths and digests from their manifests before relying on them.

* `qcur111-check.log` reports exit 0. `qcur111-runs.log` reports heap exhaustion
  (−5). `quagg113.log` already includes `qcur111-controls.log` with the 13
  ordinary batches. Its 720 ITFs have 46049 states, 507 refused, 199 unavailable,
  nine match, one legacy and four pending. Preserve aggregate digest
  `f1ffa58e085205da55c2771a93103a20ae5e8009257ae6f65958408836fe41d8`.
* `qcur111-sim.log` timed out (124). `qir114.log` records ordinary compilation
  only (0). `qsm115.log` failed validation (1) after evaluator exit 0.
  `qread115b.log` reports independent validation (0) of those same 1000 traces,
  97000 states. Count one corpus, preserve the failed attempt.
* Keep the earlier witnessOrigin no verdict distinct from the explicit-main
  qmain113 series. `qsummary116.log` reports ten required violations with
  33, 14, 35, 30 and 62 states respectively for each driver in suffix order.
  `qref113.log` is partial. Require all ten originals even where bytes coincide.
* `qmain113-verify.log`, key
  `5066e6ef69b99662118177a3e9632ec75ebe44611a5cab063b6aacf932fe96c5`,
  shows timeout and teardown permission errors, empty output and no clean final
  exit in the copy. The later summary records no verdict at 180 seconds.
  Reconcile terminal status and cleanup before further work. Infer no phase,
  depth or state count. Never repeat the unchanged exhausted search.

These are historical comparisons only. Both source inputs change. Require fresh
affected evidence on the reviewed split, reusing intact exact post-change passes
where allowed. Never rerun the old model to fill comparison gaps. Missing
originals leave the corresponding comparison open.

### Invocation and discovery

For the coordinator only, use the pinned Raven revision
`9fb5bc05a5e8e5299daec843e15e59b1f72c0258`, existing readiness
`raven veil install --check` and shared slot discipline. Below C and T stand for
the repository-relative paths above. Prefix each individual command with
`python3 -B scripts/migration/formal.py --seconds 180`. Substitute a single
literal selector or path per placeholder and use separate private output directories.

```text
raven quint check C
raven quint check T
quint test T --main delivery_custody_cases --match REGEX --backend rust --seed 12345 --out-itf DIR/{test}.itf.json
raven quint verify C --main delivery_custody --init proofInit --step proofStep --invariant safe
raven quint refute C safe --main delivery_custody --init init --step DRIVER --seed 42 --sim-samples 20000 --sim-steps 96
```

Compare original and new discovery plans using retained listings or source
inventory and the coordinator's `raven verify --list` for the services directory
and project. Pinned `formal/discover.odin` scans local declarations. Neither
path has a raven.json override or skip. Expect the original simulation on C,
zero local runs there, and typechecking plus all 720 local runs on T without
a second simulation. `cli/verify_steps.odin` builds an anchored union from local
runs. Selecting C alone no longer covers T. Select both paths or their directory
for combined coverage. Check imported freshness, unchanged unrelated selections,
replay associations and no unresolved or skipped work. Runs alone can count as
a machine for replay discovery. Preserve every existing aggregate gate even if
its single batch exhausts memory. Individual batches cannot certify that gate.
If discovery, replay binding or execution requires configuration or tooling
changes, stop for separate review. No skip entry, dummy actions or reduced regex.

After both checks and before the single exhaustive search require the following.

* Run full ordinary Rust simulation on C. The reference CLI arguments are
  `quint run C --main delivery_custody --init init --step step --invariant safe --max-samples 1000 --max-steps 96 --seed 12345 --backend rust --verbosity 1 --n-traces 1000 --out-itf DIR/{seq}.itf.json`.
  Use one transport. Prefer the previously reviewed file protocol only after
  renewing its commit-specific approval and all preconditions on C. It uses
  `quint_evaluator run ABS_C --main delivery_custody --init init --step step --inv safe --seed 12345 --max-samples 1000 --max-steps 96 --n-traces 1000`
  under separate coordinator evidence, never as a formal CLI alias. Rebind
  compiler IR and selector checks, pinned evaluator 0.8.0, tools and validator,
  isolated storage, resource justification and complete transcript including
  Result true. Preserve the prior separately justified 1200-second file-mode
  allowance only with renewed justification. Require exact untouched numeric
  outputs 0..999, 97 indexed states each. Output order is not generation order.
  No direct evaluator for T or proof. Missing approval or validation leaves
  that route open.
* For REGEX use the existing source-order ordinary list sliced at offsets
  0 through 12 with stride 13, each an escaped anchored `^(name|...)$` of
  55 names, and one separate `_control$` batch. Require exact disjoint
  equality of expected names, individual successful verdicts and ITF stems,
  no ignored tests or extras. Compare each directed trace by name and each
  simulation output by numeric index against originals. Preserve raw hashes
  and explain metadata differences including T's source. Compare decoded
  typed states exactly, respecting map/set semantics and list order. Reject
  duplicate keys, truncation, missing indices, wrong source/status, extra
  variables, non-Full states, changed initRow, incomplete 197-tag stores,
  dispatch errors and ordinary violations. Inventory actual inputs, cuts,
  effects, violations, coverage, clean twins and dispositions, including
  pending control prefixes. Totals cannot replace per-step comparison.
* Require the original independent two-way full-label join review, unique
  writers, total priority and refusal, outside votes, frames, histories,
  resolver wiring, safe clause mapping and exhaustive input-class correspondence.
  Record actual per-tag domains, cases and successors including identity,
  nonempty root choices, sticky sink, guard definedness and fold order
  independence. Keep all eight family limits in the original ledger, 135170
  rows including root and sink, 4325376 local cases, 32 successors except
  16384 captures plus identity on the empty first-failure row. No clipping.

Require one complete automatic Rust-first tagged-union verify of safe with
definedness, actual engine, states, depth and completeness. Require separately
all ten refutes, substituting each random and witness action for DRIVER. Preserve
full-support 0..63 choice, exact scripts (clean 60, challenges 32/13/34/29/61),
ordinary membership and equal pre-states through the challenge. Check first
wrong effect against the corresponding twin and directed control, respectively
wrong-object consumption, unsafe exec, acceptance without EOF including the
publication extension, premature receive and erroneous match. Retain ordered
stimuli and minimized violating prefixes. No control substitutes for another.

Bind each result to the checked commit, complete source and tool hashes, options,
seeds, limits, engine, evidence key, final exit, cleanup, full log paths, lengths
and hashes and trace inventory with digests. Reference existing records directly.
Report all differences. Timeout, exit 3, missing engine, incomplete logs, unexplained
drift or missing coverage leaves acceptance open. No identical timeout retry.
Keep current-consumer offline replay, mutation, safety and final integration gates
separate and intact. This design records no new execution or acceptance.
