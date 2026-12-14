# cliargs test evidence

## Coordinator verification

Sonnet's shell required separate approval, so the coordinator ran the
checks in the pinned mise environment. `mise run test:cliargs` exited 0 in
113.88 seconds. The local log is `.raven/noko-cliargs/co-repair.log`.
The SHA-256 digests of the proof, model, production code, runner and native
tests were unchanged across the run.

- Raven audited 827 declarations including 379 theorems in the Lean model.
  The proof covers the model. The replay and native tests check Odin.
- All 16 named Quint runs passed and replayed without leaks or invalid frees.
- The runner replayed 100 generated traces of up to 60 steps, with no leaks
  or invalid frees. Quint sampled 1,000 runs with seed 12345 and no reported
  violation. Frequent resets limit typical prefix lengths.
- All 14 native tests passed with bad-memory checking in debug and speed builds.
- The compiler dependency check reported only `odin/cliargs` in the checkout.
- An external consumer checked 908,624 parser results at both optimization
  settings (`-o:none`, `-o:speed`). Its independent grammar used an empty
  command spec, varying the two remote capability bits. It covered all
  sequences of zero to five words from eleven options and values, plus
  50,000 deterministic samples up to 31 words long.
- The gate rejected the changed terminator flag and both minimized traces
  under `tests/invalid/`. The original runner had accepted the inconsistent
  argv and printed the synthetic marker in its mismatch diagnostic.
  The repaired runner rejects both without echoing the marker.

## Repairs in this pass (review.md F1, F2, F5 and coordinator findings)

Model, `cliargs.qnt`:

- F1: the helper `fail` collides with a Quint 0.35 built-in. It is renamed to
  `errSt` at its definition and every call.
- F2: `action check(cond)` with `action keep` stuttered every variable, so each
  named run emitted a second `push` row with the same `op` and `arg` and the
  replay appended the argument twice. Every `.then(check(c))` is now
  `.expect(c)`, which asserts on the current state without a new row. `check`
  and `keep` are removed. All assertions are kept as written; none weakened.

Replay, `replay/main.odin`:

- Trace text never reaches the driver. `decode_action` maps `op` to an action
  type and `arg` to an index into the static `ALPHABET` (the 23 keys of the
  model's `TABLE`). An unknown op, an unknown argument, a capability set outside
  0..3, or a non-empty `arg` on `init`/`reset` is a decode fault with a fixed
  message that does not contain the value. The action holds `arg_id`, an `int`,
  so the driver's default action printer shows a number, not argv bytes.
- The replay argv is built from `ALPHABET` strings. There is no clone, so there
  is nothing to free and no allocation failure path that could leak. A failed
  `append` returns `false` and leaves argv unchanged.
- `decode_expected` maps outcome, target, code and item kind to the cliargs
  enums. An unknown string is a decode fault with a fixed message. Diffs print
  enum names, never trace strings.
- `argv` is now decoded and compared on every state: `argv_len` and
  `argv_equal`. A trace whose argv differs from the replay's own argv fails,
  for example a second state changed to `["CORRUPTED"]`.
- `remote`, item `value`, `rest` and `argv` are compared by equality and length
  only. The `hasTerminator` field and the `terminator_run` case are kept, so
  `scripts/check-replay-mutation.py` still sees `field hasTerminator: expected`.
- The capability bit set is built from `caps & 1` and `caps & 2`, not a
  `transmute`, so reordering `Remote_Cap` cannot change the meaning.

Not changed: `cliargs.odin`, `cliargs_test.odin`, `design.md`,
`design-review.md`, `proofs/Cliargs.lean`, `review.md`, vendor, mise.toml.

## Independent review

Neon approved the repair in [review-r2.md](review-r2.md). Its independent
gate also exited 0, and all 20 mutation and decoding checks passed. The
coordinator updated these notes and [implementation.md](implementation.md)
with the verified results and the pinned compiler inspection that the reviewer
had flagged as missing. The default `mise run test` including this package
also passed (local log `.raven/noko-full-cli.log`).

## Additional mutation checks

The coordinator independently changed each of nine values in fixed traces.
The runner rejected changed argv and terminator expectations as state
mismatches. An out-of-alphabet push, unknown outcome, target, diagnostic
code or item kind, and nonempty init and reset arguments failed decoding.
All nine processes exited with code 1 and no synthetic marker in the output.
