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

The authored Lean target states and implements the two-way case correspondence,
source-state dependency, initialization and conditional path induction. The
case correspondence includes all five write predicates on every path through
`applyInput`. `one_step_iff_case_obligations` gives the preservation obligation
with each branch and its symbolic operands explicit. Discharging
`OneStepCases` for every branch is open. The conditional reachability theorem
requires that proof before it can establish universal safety. Coordinator
execution and independent review of this increment are pending.

## Coordinator execution

Run from the checkout root. Keep the following inputs and logs in a private
run directory and capture final statuses for each command. Run the commands
in order, continuing to proof only after the translation and mapping controls
exit successfully.

```sh
binding=tests/browser_account/proofs/binding
binding_run=$(mktemp -d .raven/browser-binding.XXXXXXXX)

python3 -B "$binding/translate.py" --extract --syntax "$binding_run/syntax.json"
python3 -B "$binding/translate.py" --lean "$binding_run/AccountBinding.lean" \
  --syntax "$binding_run/syntax.json"
python3 -B -m unittest discover -s "$binding" -p test_translate.py

python3 -B scripts/migration/formal.py \
  --input odin/webauth/account_binding.qnt \
  --input "$binding/translate.py" \
  --input "$binding/Semantics.lean.in" \
  --input "$binding/test_translate.py" \
  --input "$binding_run/syntax.json" \
  .raven/raven lean prove "$binding_run/AccountBinding.lean"
```

Review the axioms printed for the named theorems and require only standard
Lean axioms. Record the commit, full input and import digests, tool versions
and Raven revision, command options, final exits, log paths and digests, and
the proof audit. This is supplementary evidence. The exhaustive Veil gate
for Slice B retains its existing no-verdict status. The previously specified
simulations, directed checks, refutations and consumer replay remain separate.
