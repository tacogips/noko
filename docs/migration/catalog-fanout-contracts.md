# Durable catalog coverage and fanout validation

Base `76fc0a7999a64b412362b17bcce27ce14c235484`. Both failures are in checks.
Implementation touches only `mise.toml` and `tests/fanout_window/check.py`.
Keep the Odin product, native cases, catalog drivers, proofs and submodule pins intact.

## Durable catalog selection

The exact population rule in `docs/migration/noko-catalog-durable.md:75` applies
to the current declarations. Its historical counts predate additional cases.
At `mise.toml:4091–4111,4114,4117,4125`, the explicit list selects tests
by qualified name and the harness checks both declared and finished counts.
Commit `c63a5fc6` added the test at
`odin/runhost/catalog_host_darwin_test.odin:481–515` without adding it to
`runhost_names`. The count check exits before the runhost binary runs.

The focused baseline extracted the task's unchanged `exact` function and
assignments from TOML and invoked its runhost count guard. Exit **1**,
complete log `.raven/completion/catalog-baseline.log`. Comparing name
multiplicities across the three files gave the following result.

| File under odin/runhost | Declared | Listed |
| --- | ---: | ---: |
| catalog_binding_test.odin | 4 | 4 |
| catalog_edges_darwin_test.odin | 5 | 5 |
| catalog_host_darwin_test.odin | 10 | 9 |

The sole missing name is `native_catalog_requires_an_adapter_and_stays_local`.
There are no extras. This test checks typed refusal before acquisition,
denial with one release and no revalidation without an adapter, successful
execution with a local fake adapter and a second release, then status with
the adapter removed and both receipts retained. Dropping it loses coverage
of the authority boundary and durable reopen.

Append that literal name once to the comma-separated list at line 4114.
Keep all 18 prior entries, the same three files and the independent checks
on declared and completed counts. Review the resulting list by multiset
equality against the declarations, with 19 distinct names. A deletion must
still trip the count guard. Retain qualification with `runhost.`, isolated
fixture, vet, one thread, fatal bad memory and successful process exit with
`Finished 19 tests`. Keep catalog and main selections at 7 and 11.

## Fanout process acceptance

`tests/fanout_window/check.py:351–355` treats a single positional ID as
malformed. The reviewed contract at `8fead7c7` is an ancestor of this base.
Its controls remain at `odin/flowgraph/tests/check.py:149–157` and
`tests/workflow_description/check.py:943–957`. They distinguish absent
roots, initialized storage with no visible head, active definition success
and invalid syntax. In particular, a missing head in initialized storage
returns exit 1 with `noko: workflow validate: not found\n`. The fanout
fixture supplies no catalog roots (`check.py:46,202–204`).

The invariant from `docs/migration/effective-plan-validation.md:36–37,48,54`
is that syntax determines routing first. Registered validation is read-only,
cannot initialize missing storage and grants no execution authority.
Plain file validation still requires the explicit file form.

* `odin/workflowdescription/request.odin:70–90,103–110,165–166` accepts
  an ASCII alphanumeric first byte followed by alphanumerics, hyphens,
  underscores or dots within 128 bytes, excluding adjacent dots.
  `does-not-exist` qualifies. `odin/cmd/noko/main.odin:599–601` dispatches
  it through `effective_validation_darwin.odin:87–98` to
  `description_darwin.odin:117–126` in that directory. With no root inputs
  `catalog_darwin.odin:272–279` fails before the Existing open.
* `a..b` fails the ID predicate. Planhost rejects the single argument before
  a snapshot at `odin/planhost/cli/decide.odin:104–114` and
  `odin/planhost/cli/cli.odin:309–318`. This preserves the legacy usage bytes.

In `case_validate_rejects`, keep the 4096-byte boundary and every preceding
file rejection. Replace only the trailing positional block and its stale
comment. For every entry in BINS call the actual binary with
`workflow validate` and each unchanged operand below. Use `expect`
(lines 250–251) on each complete tuple, with mode and operand in diagnostics.

| Operand | Exit | stdout | stderr |
| --- | ---: | --- | --- |
| does-not-exist | 1 | `b""` | `b"noko: workflow description: catalog unavailable\n"` |
| a..b | 2 | `b""` | `b"noko: workflow: usage\n"` |

Use a fresh private directory under WORK per invocation with empty home,
working and temporary subdirectories. Use the capture and timeout behavior
of `run` with explicit cwd and a fresh PATH-only ENV extended with private
HOME, TMPDIR, TMP and TEMP. Inherit no catalog variables, descriptors or
credentials. Pass no launch options. Snapshot the entire fixture recursively
before and immediately after each call and require equality via `check`.
Include relative names, entry kinds, symlink targets without following links
and regular file bytes. Empty directories must stay empty, including hidden
paths. Keep the existing file state, event ledger, digest, process lifecycle
and mode parity checks. An unconditional usage response fails the first row.
Sending malformed IDs to catalog lookup fails the second. Either row must
fail on any added output or persistent fixture write.

## Evidence and acceptance

With ODIN_CHECK_RELEASE unset,
`mise exec -- python -B scripts/migration/run_checks.py --jobs 1 build:noko-check`
exited **0** for the execution artifact only (zero checks, complete log
`.raven/checks.fu9fcy1m/builds.log`). A focused offline probe of
`.raven/check/noko` in a private cwd and HOME under the resolved Odin run
directory observed both exact tuples above and an unchanged tree after
each. It exited **1** on the original line 355 comparison. Complete log
`.raven/completion/fanout-baseline.log`. The replacement assertions should
pass on this same product.

After implementation, the sealed verify node runs this batch once with
ODIN_CHECK_RELEASE unset and the repository mode selectors unchanged.

```sh
mise exec -- python -B scripts/migration/run_checks.py verify:catalog-durable verify:fanout-window verify:check-modes verify:safety
```

Require exit zero and complete runner, task and native logs on the sealed
commit. Preserve dependency gates, Lean proofs, Quint witnesses, production
replays, mutation controls and real process checks. These results and
independent review remain pending. The coordinator runs
`mise exec -- python -B scripts/migration/run_checks.py --all` at integration.
