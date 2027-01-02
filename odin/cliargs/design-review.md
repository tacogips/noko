APPROVED

Reviewer: Opus (design-review step, Riela session noko-cliargs-session-7).

## Rationale

The design meets every requirement in the task. Its section 5 contract is
determined by the section 4 semantics. A byte-level Lean model of section 4
proves the contract with no hypotheses on strings and no extra axioms. The
review found and repaired six defects (D1 to D6 below).

## Gate evidence

- Command: `mise exec -- .raven/raven lean prove odin/cliargs/proofs/Cliargs.lean`
- Runner: this agent's shell was not allowed to run the command ("This command
  requires approval"). The proof was checked by the coordinator's verifier
  loop instead: `.raven/noko-cliargs/watch.sh` calls `.raven/noko-cliargs/prove.sh`,
  which hashes the file, runs the exact command above, checks the hash again
  with `shasum -c`, and writes `.raven/noko-cliargs/co-proof.log`.
- Final report (complete log `.raven/noko-cliargs/co-proof.log`, run directory
  `.raven/noko-cliargs/audit.JYr9TxtM`, started after the last Lean edit):
  ```
  Exit: 0
  a8e01dbfdf85a9a28a6e53934440917befb33a6d4c8fd5da7c874bc1afd65e95  odin/cliargs/proofs/Cliargs.lean
  axiom audit ok: odin/cliargs/proofs/Cliargs.lean (827 declarations, 379 theorems, only propext/Classical.choice/Quot.sound)
  ```
- Earlier failing reports (hashes `fcb3318c…`, `b97bc6e4…`) had mechanical
  Lean errors: deprecated `if_true`/`if_false`, `le_refl` not in core, extra
  case bullets, split shapes in `resolveLong_*`, and `optStep_none`. These were
  fixed without changing any definition or theorem statement. Two style
  linters (`unusedSimpArgs`, `unnecessarySimpa`) are turned off; they do not
  affect what is proved.
- `grep -wE 'sorry|admit|axiom|native_decide'` finds nothing in the proof.
- `mise exec -- sh scripts/verify-design.sh cliargs`: see the last section.

## Workload check (Rust at 3c7ee38)

- `scanner.rs`: `classify_arg` matches section 4.1. The Rust code clones every
  token, `rest()` copies, and `LeadingDashValue(arg.clone())` puts argv bytes
  into error text. The design removes all three with borrowed tokens, a
  `Diagnostic` that has no string field, and a `take` that never consumes a
  flag-like value.
- `remote.rs`: `validate_remote_selector(Option<&str>, bool)` rejects only `""`
  and `"*"`. A caller that drops a parse error still gets `Local`. The design
  removes this with a one-shot `parse`, a zero value of `Reject`/`None`, and a
  name grammar.
- `git grep noko_cliargs 3c7ee38 -- '*.rs'` lists 46 files. No command parses
  `--remote` or `--all-remotes`. The flags appear only in catalog rows. So it
  is correct to design selection from the requirement.

## Requirement coverage

Local, named and all targets (T4 to T6). Duplicate and conflicting flags
(T7a). Missing, wildcard and unsafe names (T7b to T7d). `--all-remotes=` (T7e).
Unsupported capability (T7f). `--` ends parsing and the tail is passed
through verbatim (T2, T3). First error is stable (T8). Diagnostic range (T9)
and index width (`T9_width`). Borrowing (T10). No argv bytes in diagnostics
(by type) and no exits (pure function). Attached and separate forms, help,
unknown options and command options (section 4.4 and section 7). `core:flags`
is rejected for the reasons stated in the design.

## Original defects and repairs (applied to design.md)

- D1 `diag.option` was specified only for `Unknown_Option`. Fix: one rule in
  4.4, matching the model's `optStep`/`step`.
- D2 `i32` indices could truncate for very long argv. Fix: `MAX_ARGS` and
  `Too_Many_Args`, checked lazily so that T3 and T8 still hold.
- D3 The contents of `buf` after `Reject` or `Help` were not stated. Fix: they
  are now stated to be unspecified.
- D4 The claim that `contextless` alone makes the package allocation-free was
  too strong. Fix: add the no-import rule and a test for it.
- D5 C1, C2 and the terminator fact were allowed as unproved hypotheses. Fix:
  they are now Lean theorems (`flaglike_iff`, `safe_pos`, `classify_term_iff`).
- D6 (found in this pass) T9 claimed `diag.arg_index <= MAX_ARGS`, which is
  false. Counterexample: an option that takes a separate value at index
  `MAX_ARGS - 1` consumes index `MAX_ARGS`, and the scan then reports
  `Too_Many_Args` at `MAX_ARGS + 1`. Fix: design.md section 5 now states
  `<= MAX_ARGS + 1` and section 7 has a row for this case. Lean `T9_width`
  proves the corrected bound and also `Item.arg_index < MAX_ARGS`. Both values
  fit in `i32`.

Re-evaluation: with D1 to D6 applied, I found no path from malformed selection
input to `Dispatch`, and no case where a selection is silently downgraded to
`Local` or broadened to `All`.

## Proved theorems (namespace `Cliargs`)

- String facts: `classify_term_iff`, `flaglike_iff` (C1), `safe_pos` (C2),
  `splitEq_spec`, `attVal_spec`.
- Contract: `T1_shape`, `T2_terminator`, `T3_tail`, `T4_local`, `T5_all`,
  `T6_named`, `T456_count`, `T7_two_selections`, `T7_bad_attached_name`,
  `T7_bad_separate_name`, `T7_missing_name`, `T7_all_attached`,
  `T7_unsupported`, `T8_stable`, `T9_diag`, `T9_width`, `T10_borrow`.
- Every theorem quantifies over all specs, all buffer sizes and all argv. None
  assumes a well-formed spec.

## Proof limits

- Lean proves properties of the model only. It says nothing about the Odin
  code.
- Arguments are `List Nat` byte lists. Odin must read strings byte by byte,
  with no decoding.
- Termination and in-bounds reads hold by construction in the model. Odin
  index safety must be shown by tests.
- Allocation freedom, value-free diagnostics and aliasing (`rest` is
  `args[T+1:]` in memory) are not Lean claims. They rest on types and tests.
- T5 and T6 are stated as decompositions with no spelled argument outside the
  chosen one. That implies "exactly one j".

## Correspondence obligations for the implementation (Sonnet)

1. Odin `classify`, `remote_name_check`, resolution and `parse` must follow
   `classify`, `remoteNameCheck`, `resolveLong`/`resolveShort` and
   `step`/`optStep`/`scan`/`parse` branch for branch, in the same check order.
   This includes the D1 option rule and the lazy `MAX_ARGS` check before each
   scanned argument.
2. Tests 2 to 4 in design section 8 cover the string functions and selection
   on small argv. Quint replay covers multi-step sequences, by sampling.
3. `Parsed.items` must be in argument order (the model reverses its stack).
   `rest` must alias `args[T+1:]`.
4. `MAX_OPTIONS = 64`, `MAX_ARGS = 1 << 20`, the code set (including
   `Too_Many_Args`) and the D6 bound must match the model.
5. No change to the Lean file without rerunning the gate. Production code must
   not weaken any claim listed above.

## verify-design.sh

`mise exec -- sh scripts/verify-design.sh cliargs` was refused in this agent's
shell ("This command requires approval"), so it did not run here and has no
exit status from this step. I read the script. It checks that the three files
are non-empty and that line one is `APPROVED` with a rationale after it (true
of this file). It then runs `.raven/raven lean prove` on the same proof file
and matches the audit line against
`^axiom audit ok: .*\([0-9]+ declarations, [1-9][0-9]* theorems?, only propext/Classical.choice/Quot.sound\)$`.
The coordinator's run on hash `a8e01dbf…` printed a line that matches this
pattern. The workflow's command step reruns `verify-design.sh`, and that run
decides whether implementation may start.
