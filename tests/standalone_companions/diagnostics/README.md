# Cleanup projection compiler diagnostic

[projection.qnt](projection.qnt) isolates the reviewed
[companion cleanup counterexample](../../../docs/migration/companion-cleanup-counterexample.md).
Each trace has an initial state, one cleanup successor, and subsequent
stuttering. The invariant `projectionPreserved` requires these literal
post-cleanup projections.

| Selected slot | `first.scratch` | `second.scratch` | `event.input` |
| --- | --- | --- | --- |
| First | absent | foreign | partial |
| Second | foreign | absent | partial |

Each slot also retains its literal identity. `step` reaches both slot
orientations with writes in first/second/event or event/second/first order.
For each order it includes both helpers. The collision case calls
`advance(who, { ...a, scratch: "absent" }, note("cleanup", who, a.scratch, ...), ...)`
with a caller-local `a` and a same-named formal in the nested action.
`stepHygienic` selects the comparison helper, whose corresponding formal is
`updatedSlot`. Both helpers call the same writer. The event records the
helper and assignment order for directed assertions and witness inspection.

An observed input of `foreign` points to wrong-slot selection. An input of
`absent` agrees with the updated slot. The independent `stepBadAbsent`
control explicitly supplies `"absent"` to the hygienic helper. It must
violate `projectionPreserved` while the slots retain the expected
post-cleanup values.

## Retained publication evidence

The supplied files are under `.riela/incoming/` for Noko
`331e1ea9e0eb84cf9b2a3622cf324e3ac3917a6c` and Raven
`9fb5bc05a5e8e5299daec843e15e59b1f72c0258`. The Rust trace
`exact_before_cleanup_run.itf.json` comes from `cleanup_prefix.qnt`
(`pubprefix1.log`). Its SHA-256 is
`69b46072ec26cd4de0e55461baadab98e5d3bc3c120694ca1f68d8303ae66999`.
`pubexact1.log` reports agreement on the first three states and exactly one
field difference at state 3.

| State | Action | First phase / outcome / scratch | Second scratch | Rust input | Raw Veil input |
| --- | --- | --- | --- | --- | --- |
| 0 | init absent | new / none / absent | absent | absent | absent |
| 1 | begin 1 A authenticated | copy / none / absent | absent | authenticated | authenticated |
| 2 | copy 1 failed | done / refused / partial | absent | copy_failed | copy_failed |
| 3 | cleanup 1 current | done / refused / absent | absent | partial | absent |

At state 3, row 4 of `pub-Publish1.stdout` records
`after.event.input = "absent"`, `observed = "removed"`, `binding = "current"`,
`who = 1`, and predicate values
`[false, true, true, true, true, true, true, false]` in the order
`safe`, `exclusive`, `completeAtPublish`, `preservePrior`,
`successRequiresDurability`, `outcomes`, `recoveryRequiresAbsence`,
`cleanupPreservesUnowned`. `pub-Publish1.json` records the raw diagnostic
invocation and its output digest. The retained positive gate in
`hpub-pos1.summary.json` reports exit 1 and
`violated safe: veil, 4 states`.

`Embed-1307-1339.txt` shows that Veil's `inlineCall` falls back to local
bindings for arguments that reference a formal's name. In
`emitted.lean.txt` lines 471 and 479–491, the cleanup branch first binds
`a := attempt who`, then binds the updated record as another `a`, then
computes `e` using that binding's scratch. The raw successor and predicate
values exhibit the capture before trace rendering.
`pubdiag-source-evidence.json`, `pubdiag-wrapper1.json`, and
`pubdiag-lower1.json` identify the source, IR and lowering inputs for this
comparison. `formal-publication-finding-review.json` records the independent
review of the original finding and its disposition.

## Coordinator invocations

Run from the checkout root. Allocate fresh trace directories for each pin
and keep the terminal exit, full log path, evidence key, engine, options,
state count and traces for every verdict. Run each diagnostic independently
so the aggregate verdict cannot skip the control or the hygienic comparison.
Compare emitted expressions, raw successors, predicate evaluations and
rendered traces with the same fixture bytes, options and bounds.

```sh
model=tests/standalone_companions/diagnostics/projection.qnt
mkdir -p .raven
traces=$(mktemp -d .raven/projection.XXXXXXXX)
mkdir "$traces/directed" "$traces/simulation"

# projection-check
python3 -B scripts/migration/formal.py raven quint check "$model"
# projection-rust-directed
python3 -B scripts/migration/formal.py quint test "$model" --backend rust --match '_run$' --seed 12345 --out-itf "$traces/directed/{test}.itf.json"
# projection-rust-step
python3 -B scripts/migration/formal.py quint run "$model" --backend rust --invariant projectionPreserved --seed 12345 --max-samples 64 --max-steps 2 --n-traces 64 --out-itf "$traces/simulation/{seq}.itf.json"
# projection-veil-step
python3 -B scripts/migration/formal.py --seconds 180 raven quint verify "$model" --main projection --init init --step step --invariant projectionPreserved
# projection-veil-hygienic
python3 -B scripts/migration/formal.py --seconds 180 raven quint verify "$model" --main projection --init init --step stepHygienic --invariant projectionPreserved
# projection-rust-bad-absent
python3 -B scripts/migration/formal.py --seconds 180 raven quint refute "$model" projectionPreserved --main projection --init init --step stepBadAbsent --seed 42 --sim-samples 64 --sim-steps 2
```

The ten named Rust runs assert each of the eight nominal variants and both
mutation orientations. The refutation requires a concrete Rust
counterexample to the same invariant. The aggregate Veil check tests for
capture with the old and reviewed upstream main pins. The hygienic check is
a separate comparison on each pin. Record any divergence as a finding.
The publication gate remains open, with its original obligations and
dependent gates governed by the reviewed disposition.

## Observed result on 2027-01-01

The independent comparison of the four original states found only
`3.event.input` different, with `partial` in Rust and `absent` in
Veil. The eight raw predicates already disagree before rendering
(`pubexact1.log`, `pubcmp1.log`). The original violation remains open.

For projection source SHA-256
`ac7e2a7d61dc7b077ba2c42de2083bbb19100a91d7cb234d155c74880fe13ad0`
on Raven `9fb5bc05a5e8e5299daec843e15e59b1f72c0258`, the type check,
ten directed cases and 64 depth-two Rust traces passed (`pfxnom1.json`).
The independent review confirmed these outcomes from `pfxjud1.summary.json`
and the three per-action logs.

| Action | Engine | Observation |
| --- | --- | --- |
| `stepBadAbsent` | Rust | Expected violation in two states, seed 42 |
| `step` | Veil | Unexpected violation in two states. The second slot was cleared and the event read `absent`. |
| `stepHygienic` | Veil | All six reachable states satisfied the invariant |

The comparison isolates capture in the generated binding sequence.
Passing the renamed diagnostic does not establish the original invariant.
Keep the original model, its failing action and every publication gate.

## Isolated compiler comparison on 2027-01-01

The original publication input is unchanged. The published Raven result
remains a violation at state 4. An independent review confirmed the
following observations using a local Quint checkout based on
`2cc1e378af2d6099e952de647182488c54e7d4be` with changes through
`66e972604ef3ee73414d56dc17f4d614711667ba`. The local compiler binds all
actual arguments in the caller's scope before introducing callee names.
A separate fix retains the original hypothesis in the single-premise
steps proof. The seven upstream Lean test files passed on this revision.

| Input | Original observation | Local interpreted comparison |
| --- | --- | --- |
| Projection step | Violation at state 2 | 10 states, no violation |
| Hygienic step | 6 states, no violation | 6 states, no violation |
| Exact publication input | Violation at state 4 | 60,007 states, no violation in 12.90 s |

The generated checker input has SHA-256
`7f66d738cf3cebc277257398e7d4d6e2bfed54c47363318e80f2f5846268e735`.
The same three-state prefix yielded 17 raw successors. Exactly one
matched the complete next Rust state. It recorded `partial` and removed
the scratch. No successor matched the prior captured state. Raw and
displayed states agreed and all eight predicates held on every successor.
The exhaustive check retained all eight predicates and the generated
definedness condition.

Local records include `qverify81.log`, `qproj82.log`, `qpub82e.log` and
`qfull82.log`. The initial import attempts failed without matching IR
signatures. All 13 signatures came from byte-identical object and IR
sets. The initial result summary used a shadowed path for the Rust
digest. Reject that summary. The corrected `results.verified.json`
(SHA-256 `ee2b2d0a0f4637ff2afec25c3014eb87e1b9b89673d44aea6ea81c4b792c0e2c`)
reuses the same logs and pins the original Rust witness above. The raw
frontier and exhaustive diagnostic keys respectively are
`f9c54bff26fd8ec4e4cf161bbe413495a5a689237831e2da5629c2c46273ed35` and
`bf1a39878a018d33192e786e5d373e582ef4a08a67de01a4b87b6d5e2ce37949`.

This is a compiler diagnosis. The patch is local. Keep the published
Raven verdict, required refutations, current Odin replay and the
[publication decision](../../../docs/migration/companion-cleanup-counterexample.md)
open until a reviewed upstream release is integrated and compared.
