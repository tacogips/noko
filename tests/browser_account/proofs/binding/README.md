# Supplementary account-binding embedding

This target uses the model at commit `67743bcffc47b660cb89defb8fb480fa2938030e`
and SHA-256 `6cb7a4d89a15a09b356968b693e62fc6e24b0e3999e49d83f5497206d51ebba9`.
The translator pins all bytes of `odin/webauth/account_binding.qnt`. The pinned
module has no imports. Its declaration prefix through `safe` contains the
closure of `init`, `step` and `safe`. Unresolved names, recursive declarations,
and unused prefix declarations are rejected. The pinned suffix contains the
directed scenarios and mutation controls.

The extracted syntax records the declaration and expression trees, including
binder and field order, literal values, operators, guards, assignments and
choice domains. The translation command rereads the pinned source and compares
its parsed tree recursively with the supplied embedding before elaborating
that embedding. Keep the extracted tree for independent review and as a keyed
input to the Lean run. The compiler resolves declarations and locals, checks
value types and complete record shapes, and emits Lean types and terms.
The controlled edits exercise both the byte pin and structural comparison.
The unsupported-token, unsupported-method, name, record and scope controls
exercise the parser and compiler separately.

The translator, its interpretation of this Quint grammar subset, and the
source-to-Lean mapping are the trusted software boundary. Independent review
must compare the parser and translation rules with the Quint source and
semantics. The Python code uses the standard library. Lean checks the emitted
declarations and proof terms. Sets denote membership predicates with
extensional equality, and literal membership comes from the exact source
list. Integers are unbounded Lean `Int`. Quint boolean formulas denote
propositions and conditionals use classical decidability. Each nondeterministic
binder retains its source domain as an existential membership obligation.
Disjunctions retain their alternatives, conjunctions share a post-valuation,
and record updates retain fields outside the named update. Actions compile
with only the old `State` in scope, and assignments test the same post-valuation
against terms computed from pre-bound values. `safe` receives the entire
valuation.

The generated `AccountBinding.lean` proves two-way case correspondence,
source-state dependency, initialization and conditional path induction.
The case correspondence includes all five write predicates on every path
through `applyInput`. `one_step_iff_case_obligations` gives the preservation
obligations with each branch and its symbolic operands explicit.
`reachable_safe` in the generated base still takes `OneStep` as a hypothesis.

The separately audited `Join.lean` supplies that hypothesis for the exact
translated relation. It uses 17 exports from the five preservation
lanes to prove `production : OneStep`, `production_cases : OneStepCases` and
`all_safe : ∀ v : Valuation, Reachable v → safe v`. The preservation evidence
records the audited closure, reviewed revisions and coordinator receipts.
[Join.lean](Join.lean) · [Recorded evidence](preservation.md#recorded-evidence)

## Coordinator execution

Run from the checkout root. Keep the following inputs and logs in a private
run directory and capture final statuses for each command. Run the commands
in order, continuing to proof only after the translation and mapping controls
exit successfully.

```sh
set -eu
umask 077
unset RAVEN_LEAN_SRC RAVEN_LEAN_OLEAN LEAN_PATH
binding=tests/browser_account/proofs/binding
binding_run=$(mktemp -d .raven/browser-binding.XXXXXXXX)

python3 -B "$binding/translate.py" --extract --syntax "$binding_run/syntax.json"
python3 -B "$binding/translate.py" --lean "$binding_run/AccountBinding.lean" \
  --syntax "$binding_run/syntax.json"
python3 -B -m unittest discover -s "$binding" -p test_translate.py

python3 -B scripts/migration/formal.py \
  --seconds 180 \
  --input odin/webauth/account_binding.qnt \
  --input "$binding/translate.py" \
  --input "$binding/Semantics.lean.in" \
  --input "$binding/test_translate.py" \
  --input "$binding_run/syntax.json" \
  .raven/raven lean prove "$binding_run/AccountBinding.lean"
```

Review the axioms printed for the named theorems and require only `propext`,
`Classical.choice` and `Quot.sound`. Record the commit, full input and import
digests, tool versions and Raven revision, command options, final exits, log
paths and digests, and the proof audit. Use the reviewed generated source and
syntax tree as inputs to the assembly recipe.
[Assembly recipe](preservation.md#coordinator-execution)

The Lean result is supplementary. The original Slice B exhaustive Veil gate
remains open after its timeout and no verdict. Quint engine definedness and
correspondence with the current Odin consumer are independent obligations.
The previously specified simulations, directed checks, refutations, consumer
replay and migration acceptance gates remain in force.

## Companion model evidence on 2027-01-01

This evidence branch is for review of Slice B. The five models are
unchanged from the formal checkout at `67743bcff`. The coordinator
checked each model digest and each recorded step and search log against
its original digest on Raven `9fb5bc05a5e8e5299daec843e15e59b1f72c0258`.
Every simulation used 1,000 samples at depth 60. All 46 requested
negative controls gave the expected violations.

| Model | Simulation and directed log | Negative controls | Positive Veil result | Positive log |
| --- | --- | ---: | --- | --- |
| Selector | `bcs-nom2.log` | 8 | 73,066 states | `bcs-pos1.log` |
| View | `bcv-nom1.log` | 9 | 22,710 states | `bcv-pos1.log` |
| Binding | `bcb-nom2.log` | 12 | No verdict at 180 seconds | `bcb-pos1.log` |
| Handoff | `bch-nom3.log` | 6 | 2,811,183 states | `bch-pos1.log` |
| Publication | `bcp-nom2.log` | 11 | 15,773,073 states | `bcp-pos1.log` |

The respective negative transcripts are `bcs-neg1.log`, `bcv-neg1.log`,
`bcb-neg1.log`, `bch-neg1.log` and `bcp-neg1.log`. The [assembled
proof](preservation.md#recorded-evidence) covers the translated binding
relation. Keep the [state-space analysis](../../../../docs/migration/account-binding-census.md),
the original timeout and the separate consumer obligations. No dependent
browser operation is authorized by this result.
