# Isolate the GraphQL operations transport test

Base `c3e7e17d42035ff365597f2ca0fa3cc9155f5545`. The only implementation
edit is in `tests/adapters_test.py`, in
`Transports.test_the_operations_entry_point_reaps_a_pending_host`.

## Failure evidence

The focused baseline exited **1**. The complete log is
`.raven/completion/prefix-baseline.log` relative to this checkout.
The probe loaded the current test through `mise exec -- python -B` with
private HOME and scratch. It traced both real per-binary prefix functions,
simulated the unsuccessful session status read with `h.status -> (1, None)`
to avoid waiting for socket timeouts, and recorded entry to
`prefix_product_controls` in place of running its builds. It kept the
original dispatch, loopback requests, cleanup, verdict and test assertions.
This reproduces the adapter failure even without any mutant build.
It gives no verdict on the product or the complete gates.

* Normal execution at `tests/adapters_test.py:2512` raised `SystemExit(1)`
  from `tests/graphql_operations/check.py:764–766` before the success
  assertion. Both prefix functions reported missing successful source runs.
* With a leak, the exit code was correct but the exact list at
  `tests/adapters_test.py:2510` contained “pure prefix parent” and
  “multi-pass source” before the intended stream diagnostic.
* Interruption passed. The exception at `tests/adapters_test.py:2493–2494`
  leaves `main` before either prefix function can run.

## Cause and invariant

The adapter fixture is wrong in both failing paths. Its contract
(`tests/adapters_test.py:6–10,289–294,2198–2200`) is to exercise process
ownership using synthetic children. The list at lines 2480–2481 patched
at 2500–2502 omits three calls in `tests/graphql_operations/check.py`.

1. Lines 750–751 invoke `verified_prefix_regression` and
   `prefix_history_oracle`. Each starts another host and reads session
   status (589–599, 618–628). The adapter child returns `{"data":{}}`
   (adapters_test.py:175) and handles a session command as a listening
   server (119–144). There is no CLI client to connect to that socket,
   and no durable session for `tests/graphql_launch/check.py:174–176`.
   Even ignoring those failed observations would leave extra hosts.
2. Line 759 invokes `prefix_product_controls` after replay. Lines 700–738
   stage four Odin mutations, build them, check the specific divergence
   of each built mutant and finally run the restored oracle on the first
   binary. Here that binary is the synthetic child. These controls belong
   to the real executable gate (`mise.toml:1929–1960`), where their
   expectations are valid.

For one simulated binary, only the pending callback may start a host.
The real `run` must reap it on every path in its `finally` (760–761)
before verdict processing or exception propagation. On completion the
only possible failure in this fixture is the injected leak (762–767).
An exception from `main` must stop all later dispatch. These are the
existing D120/D121 ownership obligations. No product or proof change is needed.

## Test change

Keep all three subtests, their private run directories, the pending
callback, state resets and every existing verdict and collection assertion.
Within each ExitStack create a fresh parent `mock.Mock`. Patch `module.main`
with `side_effect=pending` and attach it and the stage mocks by name
using `attach_mock`. Extend the explicit cases tuple with both per-binary
prefix functions and the final product control. Patch only the loaded
operations module for this subtest. Use ordinary mocks without wraps
for the stage bodies. Leave `run`, `Host`, `close_all`, the leak scan
and the verdict real.

Set `b = self.binary`, `s = h.RUN / "binary0"` and `n = Path(b).parent.name`
inside the patch. Compare the complete parent `mock_calls` with an
independently written list of `mock.call` entries using `self.assertEqual`.
Do not derive the expected calls from the patch tuple or observed calls.
Normal and leaked runs must each produce this sequence exactly once.

1. `main(b, s)`
2. `verified_prefix_regression(b, s, n)`, then `prefix_history_oracle(b, s, n)`
3. `empty_objects`, `other_identity`, `failed_child`, `disconnected_rerun`,
   `object_refusals` in that order, each with `(b, s, n)`
4. `public_boundary()`, `replay_model()`, `prefix_product_controls(b)`

Interruption must record only `main(b, s)`, including when its side effect
raises. Keep the exact runtime error match and require empty failures.
Normal still needs the success banner and empty failures. Leaked still
needs exit 1 and exactly `["a token appeared on a host stream"]`.
Check `self.assert_collected(1)` on all three paths before unittest
cleanup can mask missing entry-point cleanup. Lines 376–382 check count,
collection, return code and closed pipes. Use unittest assertions throughout
so Python `-O` retains them.

## Evidence to collect

Before sealing, run only the focused method in both interpreter modes.
From the checkout use `root=$(mise exec -- python -B scripts/odin_paths.py)`,
then `run=$(mktemp -d "$root/run.XXXXXXXX")`. Clean only that private run
on exit. Leave `ODIN_CHECK_RELEASE` unset and retain the inherited internal
tool paths. Capture each command's complete output and exit status under
`.raven` outside the temporary directory.

```sh
case_name=Transports.test_the_operations_entry_point_reaps_a_pending_host
mise exec -- env HOME="$run" TMPDIR="$run" TMP="$run" TEMP="$run" python -B tests/adapters_test.py -v "$case_name"
mise exec -- env HOME="$run" TMPDIR="$run" TMP="$run" TEMP="$run" python -B -O tests/adapters_test.py -v "$case_name"
```

Both must exit 0 without probe substitutions. As negative controls,
repeat the focused probe with three separate in-memory copies of
`tests/graphql_operations/check.py`'s `run` function, removing just
one of lines 750, 751 or 759 per copy. Require one unique match for each
call. Use a temporary Python driver with `sys.path.insert(0, "tests")`,
import `adapters_test`, and wrap its `load` for `operations_entry` only
to get the normally loaded module `m`, edit `inspect.getsource(m.run)`
as above, execute `exec(compile(source, m.__file__, "exec"), vars(m))`
and return `m`. This preserves the original imports and module paths.
Run `unittest.main(module=adapters_test, argv=["probe", "-v", case_name])`
via `mise exec -- env HOME="$run" TMPDIR="$run" TMP="$run" TEMP="$run" python -B`.
Each omission must exit 1 with the named call missing in the sequence
comparison for normal and leaked paths, while interruption stays clean.
An import error, timeout or unrelated failure proves nothing. Leave the
checked-in operations harness untouched.

On the sealed commit the verify step runs one batch.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:verdicts verify:graphql-operations verify:check-modes
```

Require runner exit 0 and completed passing results with full log paths
and exit statuses for every task. Preserve both adapter modes, all real
prefix regressions, model replay, proofs, mutation controls and restored
binary checks. No duplicate precommit batch. The coordinator owns the
full integration run.
