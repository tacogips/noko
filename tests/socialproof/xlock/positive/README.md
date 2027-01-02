# X acquisition fragment certificate

`Acquisition.lean` is the standalone entry point for the first feasibility
delivery in [the reviewed design](../../../../docs/migration/socialnative-x-positive.md).
It imports only Lean's `Std`. The generator starts from the pinned 43,628
bytes of `x_submission.qnt`. It emits the full byte payload in a balanced
tree of ASCII chunks of at most 256 bytes, and emits local lexical and typed
derivations only for the selected spans in `coverage.json`. The map uses
one-based inclusive line ranges and zero-based half-open byte ranges. It
records declaration dependencies and the actor, outcome and clause coverage
for the local proofs.

The checked local scopes resolve references through type-indexed slots and
calls through previously emitted declarations. Each use specifies its source
slot independently of the destination argument name. Blocks compose the
rendering and evaluator under an explicitly extended environment. The typed
constructors evaluate integers, records, lists, sets, guards and lexical bindings. They
carry definedness separately from values, check bounds on `nth` and
`replaceAt`, and restrict `if` definedness to the selected branch. Local
definitions and call arguments must be defined. The checked `record`
action constrains the entire next state and all seven input fields.
`audit_bytes.py` independently compares the literal tree with the source and
checks the generated declaration identities, anchors and use of the typed
constructors. Review the fixed interpretation in `Kernel.lean.in` and
`Source.lean.in` against Quint.

The symbolic proofs cover indices 1, 2 and 3 for three-caller states.
Flock and validation each check the source-derived `value` binding before
reducing the guard and both successor assignments. The byte audit checks
the factored expressions with the same constructor and dependency rules as
the inline bodies.
Successful validation clears the cause. Flock preserves the empty cause
on held, and an `EWOULDBLOCK` conflict preserves the acting fd and both
opponents through cleanup. The acquisition theorem requires the acting
caller's empty pre-cause. The certificate gives enabled examples for held
and contention in both process orientations, plus a local child conflict.
An unsafe-leaf validation witness checks that metadata I/O takes precedence
and rejects a successor with the unsafe event substituted.
The original close and exclusive clauses are exercised by ordinary positive
steps and the three original mutant transitions. The fixture edge separately
checks the call that passes its local `leaf` into the event's `value` parameter.
Two fixtures alter one successor assignment each and require the source edge
to reject both alterations. The Lean prefix witnesses use the selected action
declarations along the choices exercised by the original step or mutant.
This increment leaves closure over every
`step` path and the full inductiveness of the cause and shape premises to
the source-bound EOF milestone.

## Coordinator execution

From the checkout root, set `run` to a coordinator-owned private run
directory under `.raven`. Run every command in the foreground.

```sh
suite=tests/socialproof/xlock/positive
source=tests/socialproof/xlock/x_submission.qnt
python3 -B "$suite/generate.py" --output "$run/Acquisition.lean" --coverage "$run/coverage.json"
cmp "$suite/Acquisition.lean" "$run/Acquisition.lean"
cmp "$suite/coverage.json" "$run/coverage.json"
python3 -B "$suite/audit_bytes.py" "$source" "$suite/Acquisition.lean" "$suite/coverage.json"
python3 -B scripts/migration/formal.py \
  --input "$source" --input "$suite/generate.py" --input "$suite/audit_bytes.py" \
  --input "$suite/coverage.json" --input "$suite/Kernel.lean.in" \
  --input "$suite/Source.lean.in" --input "$suite/Proofs.lean.in" \
  raven lean prove "$suite/Acquisition.lean"
```

Record the checked commit, source and certificate sizes, terminal exit and
complete log path and digest. Inspect the kernel axiom output for the
source judgments, premises, universal proofs and controls. A generation
result supplies files for the checker. The coordinator's proof log supplies
the kernel verdict.

For each disposable control, set `control` to one of the names in the
table and execute the following. The generator checks the pinned source
before applying the single in-memory edit. The byte audit uses the emitted
changed source so the mutation reaches Lean. Bind both sources in the
formal invocation. Record the failing declaration and terminal exit. A
wrapper error, byte audit error, timeout or unrelated failure supplies no
semantic rejection.

```sh
python3 -B "$suite/generate.py" --control "$control" \
  --control-source "$run/$control.qnt" --output "$run/$control.lean" \
  --coverage "$run/$control.json"
python3 -B "$suite/audit_bytes.py" "$run/$control.qnt" "$run/$control.lean" "$run/$control.json"
python3 -B scripts/migration/formal.py \
  --input "$source" --input "$run/$control.qnt" \
  --input "$suite/generate.py" --input "$suite/audit_bytes.py" \
  --input "$run/$control.json" --input "$suite/Kernel.lean.in" \
  --input "$suite/Source.lean.in" --input "$suite/Proofs.lean.in" \
  raven lean prove "$run/$control.lean"
```

| Control | Expected rejection |
| --- | --- |
| `drop-child` | The opponent normalization loses a caller. |
| `clear-advance` | The checked advance result fails the empty-cause equation. |
| `lose-opponent` | The opponent normalization no longer holds. |
| `mutate-event` | The exact flock successor or the conflict enabled witness fails. |
| `drop-acquisition-clause` | The flock event view or stale-cause negative witness fails. |
| `wrong-update-index` | The caller update equation fails. |
| `wrong-field-type` | The Lean field-override constructor rejects the integer assigned to `hold`. |

The three mutant-edge proofs and the stale-cause example are positive Lean
obligations about rejection by the original acquisition predicate. Preserve
the separate original refutations. Full module lexing and root closure, init
and preservation for all of J, all 21,600 acquisition keys, cursor proofs
and Veil, and original production replay and integration gates remain open.
