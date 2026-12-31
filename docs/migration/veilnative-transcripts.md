# Judging bounded Raven transcripts

## Invariant and scope

One accepted native row requires one complete, consistent account of the
requested case. The command, closed stdout, closed stderr, final status,
bounded trace (for a violation) and required artifacts must all agree.
A parse failure leaves the obligation open even at exit 0.

This refines [the bounded verification contract](veilnative.md) for Raven
`9fb5bc05a5e8e5299daec843e15e59b1f72c0258` from
`.riela/incoming/raven-commit`. Producer paths below refer to the archive
under `.riela/incoming/pinned/` (`cli/check.odin` and `formal/`). This
revision retains F1–F3 from `5c10dba0` and addresses the remaining F4 in
`formal-bounded-diagnostics-review2.json`.
After independent approval limit implementation to these files and purposes.

* `scripts/local_quint_native.py` owns native request validation, transcript
  judgement and value decoding.
* `scripts/migration/formal_cases.py` may adapt native rejudgement and
  continuation validation only, including private helpers for those checks.
* `tests/retrieval/test_native_quint_cases.py` and
  `scripts/migration/test_formal_cases.py` cover offline compatibility and
  rejection. In `tests/retrieval/test_parallel_quint.py` adjust only the
  native wire assertions in RealParallelVerification.

Keep the public interfaces, other probes, raw child judges, scheduler,
slots, locks, publication, immutable receipts, history and retry rules.
Leave all shared fingerprint algorithms, covered files, hash comparisons,
versions and schemas intact. Changed judge and driver bytes naturally change
`Case.inputs().implementation` and `execution.drivers`. Never substitute old
digests, rekey history or bypass invalidation. No other tooling, model, proof
or replay edits. All 18 obligations, preflights, mutations, overlap,
historical comparisons, artifact checks and integration gates still apply.

Both incoming failures stop at `RESULT.fullmatch`. Fixing that alone leaves
two independent failures. The diagnostic filter never sees the word
`rust`, and `printed_state` expects one record where Raven prints a sequence
of assignments containing nested `Rec` values. The current seed scan can
also mistake arbitrary text for evidence. It ignores sample, step and thread
disagreement. The current state scan skips garbage before the first header.

## Bind the request before reading the result

Use the immutable case and actual argv. Compare against the command built
by `scripts/local_quint.py` with the selected executable, exact staged harness
H, declared property P, and selectors B equal to
`--main bounded --init bounded_init --step bounded_step`.

```text
quint verify H B --invariant P
quint refute H P B --seed 42 --sim-samples 20000 --sim-steps D
```

Require safe/verify or reachable/refute respectively. Check D against the
case and staged harness, including its original initializer and action.
Keep verify depth zero for base, one for induction step, eight otherwise.
Refute uses one for the weak control and eight for the two reachability
suites. Reject missing, extra, repeated or contradictory options, including
an explicit backend, max-steps, or an injected selector. The thread count
is Raven's internal `REFUTE_THREADS = 4`. Do not add it to Noko's argv.
Keep the native endpoint null and the limit 180 seconds. Neither printed
options nor a trace can replace the recorded request.

These bounds describe the production obligations in `veilnative.md`.
Keep the general typed API for other probes, including depth-zero verify,
option changes and fresh overlap purposes. Validate against their actual
request and generated harness. Never infer a different bound from a label.

### Original command on first judgement and reuse (F1)

1. On launch `formal_cases.run_attempt` materializes `case.command(cwd)`.
   `run_phase` owns the actual vector in the closed row. For every native
   judgement require `execution["argv"]` as a nonempty list of strings.
   Compare every token, including absolute selected Raven and H, against
   the independently constructed form above and the bound case vector.
   Check row seconds too. Never default an absent vector to `case.argv`.
   Native commands have no output-path rewrite. Read endpoint from the
   case at first judgement and also check the persisted null on reuse.
2. On native cache reuse and both kinds of continuation, first require
   the existing immutable receipt at `receipt_path`, intact manifest via
   `store.origin`, matching history, intent and `store.key(row["inputs"])`
   equal to the original key. Require the referenced file to be that
   attempt's `result.json`, with matching key, retry and endpoint in
   `intent.json`. Retain full record equality on reuse and
   unique parent key plus combined log hash, `parent_row` field, tool,
   revision and implementation comparisons on continuation. Retain the
   existing version-2 evaluator comparison with the version-3 manifest.
   Keep complete stream, preflight, product and rejudged field comparisons.
3. Recover the exact physical vector **from that original manifest**.
   Its case inputs store normalized argv, not another physical path.
   Require the expected absolute executable, matching recorded Raven
   executable identity and tool digest. Derive the harness relative path
   from the checked staged closure and sibling `bounded.qnt`. Require its
   exact `<stage>/` form in the original logical vector. Remove that exact
   relative suffix from the recorded absolute H to recover the old stage
   root lexically. Reject dot segments, alternate spellings and
   wrong directories. Expand only the designated stage operands. Require
   exact equality of the expanded vector to the raw row, of the normalized
   vector to the independently built native request and original case argv,
   and of the normalized tail after the executable to `inputs.execution.argv`.
   Require 180 seconds in the native row, logical case and execution.
   Validate the original preflight vectors the same way, in order, with
   the same executable and stage root for source and harness. Preserve the
   recorded empty preflight for direct probes that requested none. Never
   drop a requested phase. Only the authenticated row binds the old root
   when scratch is gone. Never read old scratch or compare its random name
   to the new one. Check current staged bytes and logical paths separately.
4. Only then bind a private native case for `rejudge` with that validated
   original argv and preflight, original purpose, null endpoint, 180 s,
   empty reason and no child authorization, installation or environment
   hooks. Keep the current checked staging for content and scratch for
   product reconstruction. Use the validated origin paths for command
   comparison. A continuation parent must be a suite case. Never use
   child Java or Rust argv as the parent request or trust a self-comparison
   with the row. Leave child dispatch and original Java endpoint restoration
   separate. Any discrepancy blocks reuse or continuation without changing
   the original row or resetting a search budget.

## Complete stream grammar

Decode complete UTF-8 streams separately from bytes without universal
newline translation. Match entire LF-terminated lines,
case and punctuation included. Reject missing final newlines, stray control
characters, extra lines, banners, trailing data and any unconsumed prefix.
Never strip arbitrary text or merge channels to find a verdict. The grammar
below uses placeholders for exact values, with positive canonical ASCII
decimal N. C is `1 state` or `N states` for N greater than one. Reject zero,
signs, leading zeroes, missing counts and wrong inflections. Bound conversion
errors must yield a failed row.

`quint_result_line` writes exactly one last stdout line. Only a violation
has a preceding trace. V and F denote Veil diagnostics defined below.

| Request and path | Entire stderr in order | Final stdout line | Raw exit |
| --- | --- | --- | --- |
| verify, proven | V | `holds P: veil, C` | 0 |
| verify, counterexample | V | `violated P: veil, C` | 1 |
| refute, Rust hit | S | `violated P: simulator, C, seed 42` | 0 |
| refute, Veil hit | S then M then F | `violated P: veil, C` | 0 |
| refute, Veil holds | S then M then F | `holds P: veil, C` | 1 |

The singletons here use exact identifier equality. Raven joins grouped
holds names with `, ` in request order and reports only the violated name
on failure. Never accept a list, substring or wrapper alias for a singleton.
Any future grouped case must validate the entire ordered request without
duplicates or omissions before crediting members.

`cmd_refute` runs Quint with `--backend rust`. Match the literal wire name
`simulator` in both places before recording engine `rust`, seed 42. Use
engine `veil` and null result seed for both Veil paths. Keep the initial
simulation options in the raw evidence. Record N as `state_count`. Require
the count on **every violation** to equal the number of printed states
including init. In `quint_verdict` both engines use `len(trace)` here.
Only Veil holds uses positive `exploredStates`. Never derive witness depth
from the result line.

```text
S  raven: engine simulator (refute): seed 42, 20000 samples, D steps, 4 threads
M  raven: no violation in 20000 samples, which proves nothing; checking every reachable state with veil
F  raven: engine veil (refute fallback): checks every reachable state
V  raven: engine veil (default): checks every reachable state
```

The labels and two following spaces are notation. V and F above are stems.
Complete them using the mandatory case suffix below. Substitute the exact
requested numbers including literal `1 steps` at depth one. Require both
seed fields on a simulator hit. No seed belongs on a Veil result. S, M, F
is the only allowed transition between engines, within one Raven process.
A miss alone supplies no verdict. Reject duplicates even if identical,
reordering, missing M, a hit followed by fallback, bare Veil on refute,
simulation on verify, other engine lines and conflicting option echoes.

### Definedness evidence (F4)

For each row require exactly **stem + `, and that ` + U + ` have a value` +
LF**. The last column selects one literal U below. V and F everywhere in
this contract, including continuation, mean the entire completed line.
There is no bare stem or set-fold variant for any of these requests.

| Staged source under odin | Original init / step | Selected P (one per request) | Stem | U |
| --- | --- | --- | --- | --- |
| retrieval/model.qnt | init / step | safe | V | R |
| retrieval/model.qnt | init / step | neverPublish, neverReturn, neverRevoked, neverInterrupted, neverStale | F | R |
| searchcli/model.qnt | init / step | safe | V | C |
| searchcli/model.qnt | init / step | neverPublish, neverBoth, neverBusy, neverDenied, neverStale, neverSource, neverInterrupted | F | G |
| searchindex/model.qnt | init / step | inductive | V | B |
| searchindex/model.qnt | anywhere / step | inductive | V | A |
| searchindex/weak.qnt | anywhere / step | inductive | F | A |
| connectors/webcollect/collect.qnt | init / step | safe | V | W |

Remove the key and two separating spaces when reading these literals.

```text
R  nth in step, replaceAt in advance, nth in advance, replaceAt in clear
C  replaceAt in setw, nth in advance, nth in anyReq, nth in moved, nth in rows, nth in safe
G  replaceAt in setw, nth in advance, nth in anyReq, nth in moved, nth in rows
B  nth in advance, replaceAt in advance, nth in bump, replaceAt in bump, nth in syncVerdict, nth in eligible, nth in readVerdict, nth in doQuery, nth in has, nth in safe, nth in framedState
A  nth in framedState, nth in has, nth in advance, replaceAt in advance, nth in bump, replaceAt in bump, nth in syncVerdict, nth in eligible, nth in readVerdict, nth in doQuery, nth in safe
W  nth in pending, nth in dispose, replaceAt in dispose, nth in commit, nth in safe
```

Bind U to the checked source, mutation, harness selectors and P before
examining stderr. Choose the stem by command path. The table shows suite
paths. Direct probes with the same roots retain U across depth, purpose,
step label and simulation option changes. Keep the original request checks.
Never infer a source from a suite nickname or accept the union of the rows.

#### How the producer selects the line

* In `formal/engine.odin`, `choose` takes the automatic Veil path V
  without backend or max-steps. `parse_request` gets P from the invariant
  option or the second positional refute operand. In `cli/check.odin`,
  `check_selectors` forwards bounded, bounded_init and bounded_step to
  simulation and JSON compilation. A simulator hit checks the selected
  definition (possibly by compilation) and returns without a wrapper.
  Only simulator Holds prints M and passes the same request to Veil with F.
* `formal/ir.odin:ir_read` selects the main module's `q::` declarations.
  `formal/defined.odin:wrapper` validates compiled names, named actions
  and the ordered `and` of named properties. It walks `q::init`, `q::step`
  and each `q::inv` argument in that order, sharing one walk. Follow
  declaration IDs through the harness wildcard import, including module
  `model` from `./weak` and `collect` from `./collect`. The counter adds no
  partial operation. Even at D = 0 the walk visits the guarded step.
  Action coverage checks imported variables without walking unrelated
  definitions, runs or replay goals for uses.
* `companion` memoizes by declaration ID, sets location to the declaration
  name and restores it on return. Ordinary `named_call` visits the callee
  before its arguments. `inline_higher` binds arguments before entering
  the higher-order body. Local bindings and inline lambdas retain the
  enclosing location. The walk visits guards and both branches, and
  visits conjunction operands left to right before building guards in
  reverse. Guard construction and removal of unused local text do not
  retract uses.
* `ir_operator` and `partial_condition` visit partial operands before
  recording the operation. List indexing gives `nth`. Both `nth` and
  `replaceAt` retain an upper bound even for nonnegative literal indices.
  All uses of `%` here have literal divisor 2, so `imod` returns before
  recording. Record fields and tuple projections are total. Generated
  guard text such as the internal `nth` for `select` is never walked again.
  `record_use` appends the first occurrence of each exact `opcode in location`
  string, with no sorting, module alias or generated wrapper prefix.
* Only opcode `fold` sets `w.set_fold`. List `foldl` in index and collection
  remains a list fold even with a Set accumulator. Quantifiers, powerset
  and selection do not set the flag. After successful wrapper creation
  and write, `veil_automatic` joins uses with `, `, appends the value
  clause for nonempty uses and only then would append
  `; set fold uses Veil's iteration order` for a true flag. It prints once
  before checking `raven_inv1` and `raven_defined` under `raven_check`,
  `raven_init`, `raven_step`. A failure before printing cannot establish
  dispatch. Undefinedness and opaque-guard errors remain fatal.

#### First visits in the four sources

Ordinary `init` contributes nothing in all four. The following paths
explain the first occurrences in wire order.

* Retrieval (model lines 35–106) reads pend in the step guards. Through
  act, advance replaces a slot for begin before reading one for finish.
  Publish reaches clear. Neither safe nor any selected goal adds a use.
* Searchcli (39–137) reaches advance via act. Commit enters setw before
  reading its world argument. Capture enters anyReq. Publish reaches
  moved through verdict, then rows. Only safe adds its own indexed reads
  in the forall. Its later rows call adds nothing.
* Searchindex (54–227, 240–319) reaches advance via act before choose.
  The source update reads its replacement argument before replaceAt.
  The add branch does the same in bump. Capture enters syncVerdict before
  its targetOf argument reaches keysNow and eligible. Query enters
  readVerdict before doQuery indexes keys. From ordinary init, inductive
  then visits safe (has before the visible read) and framedState.
  From anywhere, framedState reads gens and calls has **before step**.
  Both are already memoized when inductive reaches them. Removing only
  `WEAK_FACT` deletes a scalar comparison and changes no use. Neither
  reachStep nor the eight replay goals is selected.
* Collection (collect lines 29–143) reaches actOn through apply. Reopen
  tests pending then calls dispose, whose local last reads the ledger
  before replacement. Commit adds one label for order, depths and ledger
  together. The guarded depth, order and item reads in safe add one more.

Exercise all rows offline and compare with separate pinned streams where
available. Both frozen simulator hits lack Veil lines. Keep unobserved
paths explicitly source-derived. Reject missing, duplicated, reordered,
foreign or unknown labels, altered punctuation, extra text, spurious
`imod`, set-fold and bare lines on these cases, including timeout parents.
Outside the table, a bare stem requires an independently established empty
walk with no set fold. Keep synthetic history inputs and their expected
lines consistent in tests. Never use an unknown selection as an empty walk
or add a production test exception.

## Trace and endpoint

Consume the whole stdout prefix as one or more blocks on violation and
require an empty prefix on holds. The supplied blocks have this form.

```text
block       = "[State " index "]" LF assignment+
assignment  = identifier " = " value LF
value       = integer | quoted-string | "true" | "false" | record | list
record      = "Rec(" [pair (", " pair)*] ")"
pair        = quoted-string ", " value
list        = "List(" [value (", " value)*] ")"
```

Use a consuming tokenizer and recursive decoder. Decode quoted strings with
escapes, preserve list order, booleans and exact signed integers, and reject
duplicate decoded keys at every level, unpaired keys, malformed delimiters,
trailing commas, unsupported values and leftover tokens. Never evaluate
text. Preserve existing strict JSON/ITF and plain record decoding for its
existing inputs, including unique keys and exact `#bigint`. Keep formats
distinct. A malformed assignment block must never fall through to a more
permissive decoder. Do not silently treat an incomplete value as projection.

* Headers and integer `bounded_used` must independently enumerate 0 through
  k exactly once in order, with k at most D. Reject gaps, repeats, malformed
  headers, extra assignments and bool-as-int. Set `witness_depth = k`.
  Require the original variable set plus the counter in every block,
  preserving the existing ITF metadata exception. Validate the types used
  by endpoint checks, especially strings, records and `shown` lists.
* Keep `check_endpoint`. For init require operation init, status Ok and
  prev equal to cur, using input/decision for collection. Check the **last**
  block for the exact suite goal. Both neverPublish goals require publish/Ok.
  Retrieval neverReturn requires search/Ok and nonempty shown, neverRevoked
  requires Denied and neverInterrupted requires publish/Interrupted.
  Search-operator neverBoth requires publish/Ok and three shown entries.
  Its neverBusy, neverDenied, neverSource and neverInterrupted require the
  corresponding status. Both neverStale goals require Stale. Reject unknown
  suite/goal pairs. A matching earlier block cannot rescue a wrong endpoint.
* Keep the exact weak mutation, anywhere, two states at counters 0 and 1,
  named inductive violation and `control_states` checks. Require init/Ok,
  prev equal to cur, existing head, active shadow, equal exact generations
  and second prev equal to first cur. Strip only the counter and round-trip
  both states losslessly through the required ITF. Only the existing
  control projection exception can yield `artifact needed` for an otherwise
  decisive trace with omitted original variables. Preserve the separate
  genuine exit-1 Rust artifact gate. No reconstructed frame or partial pass.

## Failure handling and controls

Require complete process and log evidence, successful launch, no cancellation
or signal, and completed cleanup for acceptance. Reject result lines on
stderr, duplicate or malformed results anywhere, status/polarity disagreement,
missing evidence, partial operator errors, undefinedness, panic, traceback,
crash, unavailable tools or infrastructure failures even with exit 0.
Exit 1 in the table is a contrary verdict and blocks acceptance. Exit 2
is usage/configuration failure. Preserve no timeout repeat, including when
logs are damaged, and the single isolated retry for a confirmed system kill.
Neither a kill nor cancellation authorizes fallback.

### Evidence for a continuation (F2)

Use one strict native diagnostic parser for judgement and for the search
check in `formal_cases.continuation`. Replace its literal engine word scan.
Require empty stdout, successful preflight as requested, intact closed logs,
complete cleanup and a rejudged unaccepted native `no verdict` on the exact
original suite case. For verify require V. For refute require exactly S, M,
F in order, with D from the parent (literal `1 steps` for the weak control).
Only this full sequence shows the Rust miss followed by Veil dispatch.
The word `rust` is absent on this path. A bare S, S plus M, or an engine
mentioned only inside an error cannot authorize Java.

* For a supervisor-confirmed timeout require just that complete diagnostic
  sequence. Preserve the actual final status and timeout cleanup signal.
  A timeout before that sequence remains undecided and cannot authorize
  another engine. Never classify a timeout kill as an isolated retry.
* For ordinary exit 3 require a further explicit, reviewed inconclusive
  search report. In `veil_automatic` the `.No_Verdict` branch calls
  `report_quint_error` then prints exactly
  `raven: --backend tlc also visits every reachable state (needs Java)`.
  Require the complete report and final hint. The hint alone proves
  nothing. For the no-error unknown-status branch with nonempty output,
  no message and inner exit 3, the reason is
  `Quint did not report a verdict (quint verify exit 3)` after
  `raven: no verdict: `. Cover that exact sequence as a synthetic wire
  case. Do not generalize to arbitrary Quint messages, exit numbers or
  free text. This branch alone cannot distinguish malformed status from
  search exhaustion. Keep ambiguous reports ineligible for dispatch.
  Use a confirmed timeout for positive continuation fixtures where the
  exit-3 reason cannot be substantiated. Retain exit-3 controls separately.

Reject any result, trace fragment, missing or contradictory status, extra
diagnostic, unavailable, disabled or skipped engine, malformed output,
compile/build error, missing count, infrastructure failure, undefined value
or inability to establish definedness. Raven also returns 3 on these paths.
Its `.Undefined` branch writes a trace to stderr. Never discard those lines.
Keep the independent case-specific authorization, native key and log hash,
reason, installation checks, endpoint, argv, teardown and bind retry gates.
Retain 180 s ordinarily and the documented 600 s step and 300 s control
exceptions only for the corresponding depth-one anywhere Java children.
The Rust artifact continuation instead requires rejudged `artifact needed`
on a decisive native exit 0 without timeout. Neither route supplies credit
for the other.

### Compatibility controls (F3)

Keep every existing offline assertion and its failure reason. The synthetic
`1 states`, `engine veil: automatic`, count-free `rust, seed 42` and
`engine rust` examples are not emitted by this pin. Update positive fixture
producers (including the history runner) to emit the pinned forms. Preserve
the old decoder tests independently and exercise every old negative by
mutating a valid pinned pair so each reaches the intended check. Retain
sink/attempt equality, reuse invalidation, timeout, kill, authorization,
bound, weak-frame and overlap controls. Do not add a production fixture mode.

In NativeCases the Python stream writer currently runs a different command
and `supervise` returns no argv. Use a private fake executable selected as
Raven and invoke the exact case command through the real runner. Capture
that actual vector and limit at dispatch as `run_phase` does. Never label
a Python `-c` invocation as the native command. In FormalCases use pinned
diagnostics and assignment blocks even for projected controls. Preserve
instant probes, call counts, historical and compact fingerprints, bind
conflict evidence and real exit-1 artifact checks. Exercise genuine timeout
and exit-3 shapes separately, including refute fallback at depth one.
Cover new scratch roots on warm reuse and both child paths. Independently
corrupt or omit actual argv, executable, harness, normalized record,
preflight, receipt, key, parent association and diagnostics. Assert no
unearned reuse and no child launch, including after replacing a parent
vector with the child's command.

In RealParallelVerification independently match the full safe and
neverReturn result lines with correct singular/plural counts and exact
row totals. Require wire `simulator` and seed 42 for stored `rust`, or
wire `veil` without a seed for stored `veil`. Keep the negative safe
assertion, two fresh overlapping groups, separate cwd and logs, exits,
depth, endpoint, cleanup, output snapshot and all cheap and live checks.

Add offline cases for every table row, singular and plural, both Veil
stems with their exact required suffixes, mismatched violation counts on both engines,
large explored counts on holds, both observed assignment
shapes, nested empty lists, escaped strings and large integers. Mutate one
field at a time across request, diagnostics, result, state, final exit and
cleanup. Include missing and conflicting seeds, wrong samples/steps/threads,
doubled results across channels, truncated stderr, bad fallback order,
count disagreement, duplicate nested fields, missing variables, bad initial
frame, counter and header gaps, D+1 and a wrong last operation after an
earlier hit. Assert failure with no fallback, artifact or accepted row.

## Offline diagnosis of the two rejected attempts

The incoming files identify Noko `46549c625c02ddef94aa8b6b1a33bb5acc5129e2`
and the Raven pin above. Both summaries report raw exit 0, failed,
accepted false, `missing matching final native result` and a null log field.
Under `.riela/incoming/` bind the following immutable pairs by SHA-256.

```text
bounded-cli1.log     5e47c473a7282433e4aeb7abec15bf48ed8c2a1cc73a98faa1db9ef8684cfcc2
bounded-cli1.result  2e817862ca75e242bcd9e078e82c078fb72ce3c7ec6f92f06640727ca18f2a9a
search-operator key  65110270b93e2ec3c2beb046ab1389260cf8f105dee61e713781349b02b22919
bounded-ret1.log     43242e0464e3a709018aff29c712596eba8d5cad05f52f90310acf58ed509f0e
bounded-ret1.result  546473f51efadb8987d122a63ec0b430511a3a2c2f2561c48fe12e51df84be43
retrieval key        c52b5a6fa5147710aec7446283b1986ef7b5f604f3995f0fcf9b915a970a9e8d
```

1. The coordinator can run a parser-only comparison offline. Verify the
   pair digests and identities first. Use the original case for each suite,
   `quint-reach-neverPublish`, reachable, init/step, depth 8, seed 42,
   20000 samples, variables cur, prev, inp, status. Never infer the request
   from a matched result. Record any missing provenance.
2. For these exact copies only, `formal_cases.closed_logs` writes stdout,
   one extra LF, then stderr. Require exactly 57 LF-terminated lines.
   Take bytes through line 55 inclusive as candidate stdout, require line
   56 to be exactly LF and use line 57 as candidate stderr. Verify byte
   recomposition. Feed only those byte slices and the expected request to
   the pure transcript decoder. Never split arbitrary live logs this way.
   Expect nine states, counters 0 through 8, endpoint publish/Ok, simulator
   seed 42, S only, depth 8. CLI ends with shown [1, 2, 3] and retrieval
   with pub true. These are diagnostic expectations only.
3. For a complete offline re-evaluation require the coordinator's immutable
   original failed row and separate stream descriptors. Match the key,
   revision, pin, model and import hashes, harness, options, tools, preflight,
   actual argv, final exit, timeout, signal, cancellation, cleanup, complete
   stream paths, sizes and digests including combined bytes. Compare the
   original separated bytes to the slices. Use recorded fields unchanged
   with the revised judge in isolation. If anything is unavailable or
   differs, report incomplete evidence and only the byte-level diagnosis.
   Never fabricate an execution record from the summaries.
4. Write a separate diagnostic outside the evidence store with original
   identities, paths, hashes, raw exit, old rejection, revised parser digest,
   observed fields, discrepancies, diagnostic exit and complete diagnostic
   log path. Leave both original rows failed and both gates open. No receipt,
   index, history, cache promotion, fallback, replay credit or repeat search.
   The parser digest participates in `Case.inputs()`, so calling the normal
   executor could start a fresh search. Do not use it for this comparison.

This document records source inspection only. Offline controls, diagnostic
execution and all formal, native, replay, safety and final integration
checks remain with the coordinator.
