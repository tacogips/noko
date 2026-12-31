# Judging bounded Raven transcripts

## Invariant and scope

One accepted native row requires one complete, consistent account of the
requested case. The command, closed stdout, closed stderr, final status,
bounded trace (for a violation) and required artifacts must all agree.
A parse failure leaves the obligation open even at exit 0.

This refines [the bounded verification contract](veilnative.md) for Raven
`9fb5bc05a5e8e5299daec843e15e59b1f72c0258` from
`.riela/incoming/raven-commit`. The producer references below are to the
supplied `raven-check.odin`. Limit a later implementation to the native
transcript judge and value decoder in `scripts/local_quint_native.py` and
offline cases in `tests/retrieval/test_native_quint_cases.py`. Keep the
public case, attempt and error interfaces. No new search, scheduler, wrapper,
receipt, history, shared tooling, model, proof or replay change follows from
this design. All 18 obligations, preflights, mutations, overlap, historical
comparisons, artifact checks and integration gates still apply.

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

## Complete stream grammar

Decode complete UTF-8 streams separately. Match entire LF-terminated lines,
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
the simulator count to equal the number of printed states including init.
Veil reports explored states, which can exceed the trace length. Require a
positive count and never derive witness depth from that total.

```text
S  raven: engine simulator (refute): seed 42, 20000 samples, D steps, 4 threads
M  raven: no violation in 20000 samples, which proves nothing; checking every reachable state with veil
F  raven: engine veil (refute fallback): checks every reachable state
V  raven: engine veil (default): checks every reachable state
```

The labels and two following spaces are notation. Substitute the exact
requested numbers including literal `1 steps` at depth one. Require both
seed fields on a simulator hit. No seed belongs on a Veil result. S, M, F
is the only allowed transition between engines, within one Raven process.
A miss alone supplies no verdict. Reject duplicates even if identical,
reordering, missing M, a hit followed by fallback, bare Veil on refute,
simulation on verify, other engine lines and conflicting option echoes.

`veil_automatic` appends to V or F, on the same line, optionally
`, and that U have a value` and then optionally
`; set fold uses Veil's iteration order`. U is the nonempty list of wrapper
uses joined by `, `. Permit either suffix alone or both once in that order.
Match only reviewed use spellings from the pinned producer or captured
fixtures, with no arbitrary diagnostic tail. This announces definedness
checks. An undefined value or failed check remains fatal. The supplied
source constructs F directly but delegates V to `formal.choose` and U to
`formal.wrapper`. V is corroborated by
`tests/deskproof/regressions/handoff/physicalInit/prefix.log.baseline`.
That combined baseline is no bounded pass. Confirm V and any additional
use spellings against pinned separate streams before acceptance. Unknown
forms stay open.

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
is usage/configuration failure. Preserve the existing no-result timeout,
confirmed kill and exit-3 handling, including no timeout repeat and only one
isolated system-kill retry. Recognize S as the simulator search diagnostic
when assessing an otherwise genuine no-verdict report. A result with a
timeout or exit 3, or broken evidence, cannot authorize another engine.
The separate Java authorization in `formal_cases.continuation` also looks for
literal `rust` and `veil` on refute. Leave that gate closed if its evidence
is absent. Never rewrite logs or relax the shared check.

Keep every existing offline assertion and its failure reason. The synthetic
`1 states`, `engine veil: automatic`, count-free `rust, seed 42` and
`engine rust` examples are not emitted by this pin. Update positive fixture
producers (including the history runner) to emit the pinned forms. Preserve
the old decoder tests independently and exercise every old negative by
mutating a valid pinned pair so each reaches the intended check. Retain
sink/attempt equality, reuse invalidation, timeout, kill, authorization,
bound, weak-frame and overlap controls. Do not add a production fixture mode.

Add offline cases for every table row, singular and plural, both Veil
suffixes, explored count larger than the trace, both observed assignment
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
