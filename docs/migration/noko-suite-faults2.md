# Noko suite faults, second batch

Design for slice `noko-suite-faults2`, base commit `0722df6`. It repairs four checks that
fail on the base commit. One of them found a product defect.

Every edit below was first tried in a scratch copy of the checkout. The complete diff is
`prototype.patch` in the slice's notes directory and applies to the base commit.
`design-logs/` beside it holds the output, and `impl-logs/` the runs of the checkout.

## 1. Verdicts

| Task | Wrong side | Cause |
| --- | --- | --- |
| `verify:definition-edits` | check | A helper parameter has the same name as a GraphQL input field. |
| `verify:definition-history` | check | A fixed count of 7. The file now declares 13 tests, all wanted. |
| `verify:legacy-profile` | check | The scratch path goes through the `/var` link. The merge is not the cause. |
| `verify:workflow-activation` | **product** | The activation host accepts GraphQL aliases that its contract refuses. |

### 1.1 Definition edits

`tests/definition_edits/check.py:278` is `mutate(server, field, ...)`. Line 357 also passes
the input field `field="promptTemplate"`, which raises `TypeError`. With the parameter
renamed, the rest of the script and `tests/definition_retention/check.py` pass. Nothing
else was hiding. The refusal is for the right reason: line 371 sends the same shape with
`field="prompt"` and is accepted.

### 1.2 Definition history

`tests/definition_history/check.py:67` requires 7 declared tests. Audit commit `8be72e3`
added six. The check runs exactly what the file declares, so the count only guards against
a lost test. A list of names guards against that and also catches a rename or a swap.

### 1.3 Legacy profile

`noko config init --profile-dir DIR` walks every component without following links
(`odin/localconfig/fs_darwin.odin:206`). That is the contract: "Refuse missing paths,
relative roots, links" (`noko-configuration-graphql.md:168`). `localconfig_test.odin:242`
tests it for a linked profile directory.

`odin/operator/tests/check.py:1099` takes its scratch directory from `tempfile`. The macOS
default is `/var/folders/...`, and `/var` is a link to `/private/var`. The same binary,
built from the base commit, gives:

| Scratch path | Result |
| --- | --- |
| `/var/folders/...` | `config.init` exit 1, reason `unsafe`. The script fails exactly as in land-2. |
| `/private/var/folders/...` | `config.init` exit 0 |
| `TMPDIR` below `/Volumes` without a link | the whole script passes |

The two parents of the merge `e6238d5` do not explain the failure:

* Against the first parent, `odin/localconfig` and `odin/operator` are unchanged. In
  `odin/cmd/noko` only test files differ.
* Against the second parent, `odin/localconfig` is unchanged. `odin/operator` differs only
  in the compile modes of `quint_check.py`.
* The directory guard that the merge brought is in `odin/configtoml`. `--profile-dir` does
  not use that package, which has its own rule for `/var` and `/tmp`.

The audit notes record a private `TMPDIR` for its runs, and land-2 used the default. That
the audit's passing `verify:legacy-profile` runs had it too is inferred, not logged.

### 1.4 Workflow activation

The brief describes this as activation without the needed expected state. That is not what
happens. The refused-by-contract request at `tests/workflow_activation/check.py:206` carries
the correct grant, origin, revision and expected state. It differs from a valid request only
in the response alias `a:`. No request passed without authority or without a state check.

The product is still wrong:

* `noko-workflow-activation.md:26` requires the host to "reject ... aliases including self
  aliases, repeated or skipped roots" through `execute_single_json`.
* `noko-legacy-graphql-public-catalog.md:175` later widened the reply to 15 members "while
  preserving strict standalone validation".
* `noko-catalog-atomic-lifecycle.md:54` limits `execute_json` to the alias-compatible shared
  endpoint: "Retain execute_single_json elsewhere."
* `flowapi.catalog_admit` still refuses the alias, and
  `odin/flowapi/catalog_activation_test.odin` tests it. But
  `catalog_registry_execute` (`odin/cmd/noko/catalog_mutations_darwin.odin:238`) now asks
  `catalog_activation_execute` first. That goes through `standalone_execute`
  (`catalog_server_activation_darwin.odin`), which uses the permissive `execute_json` in
  both passes.

Aliases on the root, self aliases and nested aliases are all accepted today. Merged
duplicate roots and skipped siblings are accepted too: the new unit test fails for them
when the policy is relaxed.

The Quint model does not decide this, because it covers no GraphQL document rules. Rust
accepts aliases as any GraphQL server does; the local contract is deliberately narrower.
No caller loses anything: the CLI toggles without GraphQL, and no client in this
repository sends an alias on these two roots.

Consolidation shares `standalone_execute` and has the opposite contract: "Honor valid nested
selections, aliases and directives" (`noko-workflow-consolidation.md`). The policy must
therefore be chosen per host.

## 2. User journey

An operator starts `noko workflow serve --catalog --activate` and sends one
`activateWorkflow` mutation. A plain request works as before, with the 15-member reply. A
request with an alias, a repeated root or a skipped sibling gets `FORBIDDEN` and changes
nothing. `--consolidate` keeps accepting aliases.

## 3. Invariants

1. The activation host performs at most one toggle per request, and only for a document
   with one plain root and no alias anywhere, including in fragments.
2. The sizing pass and the real pass use the same policy. A document refused by the first
   never reaches the second.
3. A refused document falls through to the typed catalog route, which refuses it as well.
4. The zero value of the policy is the strict one.
5. Consolidation behaves as before.
6. A profile directory reached through a link is refused and nothing is written.
7. A lost or renamed catalog history test fails its gate. An added one runs and passes.

## 4. Packages, API and ownership

No exported API, schema, wire format, dependency or package boundary changes. The new field
and procedure are internal to `odin/cmd/noko`:

```odin
Standalone_Mutation.aliases: bool
standalone_run :: proc(server: ^gql.Server, m: ^Standalone_Mutation, body: []u8,
    limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error)
```

Ownership is unchanged. `standalone_execute` destroys the first response when it goes on to
the second pass, and otherwise returns it. `catalog_activation_execute` destroys an
unplanned response before it falls through. There are no threads, new allocations or
callbacks.

Lean and Quint: nothing new. No state transition or arithmetic changes, and existing proofs
and models stay as they are.

Gekko gaps: none. This slice has no UI code.

## 5. Files

| File | Change |
| --- | --- |
| `odin/cmd/noko/catalog_server_activation_darwin.odin` | policy field, `standalone_run`, both passes |
| `odin/cmd/noko/consolidate_serve_darwin.odin` | `aliases = true` |
| `odin/cmd/noko/catalog_activation_darwin_test.odin` | two tests |
| `odin/operator/tests/check.py` | real scratch path, output in a failure, link refusal |
| `tests/definition_edits/check.py` | parameter name |
| `tests/definition_history/check.py` | required names |

## 6. Acceptance

Expected values come from the contracts quoted above, not from program output.

* `catalog_activation_single_root_test`: the plain mutation returns
  `{"data":{"activateWorkflow":{"accepted":false}}}`, because the zero root cannot open. Six
  variants are `Rejected` with `Forbidden`: root alias, self alias, nested alias, alias in a
  fragment, repeated root and skipped sibling.
* `consolidate_host_honors_aliases_test`: `a: consolidateWorkflows(...) { ok: accepted }`
  with no sources returns `{"data":{"a":{"ok":false}}}`.
* The operator check also requires exit 1, reason `unsafe` and an unchanged tree for
  `config init` through a link.

Mutation controls. Make each change in a scratch copy, never in the checkout.

| Control | Must fail | Tried |
| --- | --- | --- |
| Set `aliases = true` in `catalog_activation_execute` | the first test, all six variants | yes |
| Remove `aliases = true` from the consolidation host | the second test, with `VALIDATION` | yes |
| Remove or rename one history test | `verify:definition-history`, naming it | yes, on the name rule alone |
| Remove `os.path.realpath` and run with the default `TMPDIR` | `documented init` | yes, that is the base commit |

## 7. The task `verify:packages`

It already exists (`mise.toml:262`) and is in the `depends` of `[tasks.test]`. This slice
adds no package and changes no import, so its content stays exactly as it is. It must not be
added a second time. `mise.toml` does not change.

## 8. Implementation instructions

1. Run `git apply --check` on `prototype.patch` from the notes directory, then apply it. Read
   the result against steps 2 to 7. Without the patch, make the edits by hand.
2. `catalog_server_activation_darwin.odin`: add `aliases: bool` to `Standalone_Mutation` with
   a comment that zero is the strict policy. Add the file-private `standalone_run` before
   `standalone_execute`. It calls `gql.execute_json` when `m.aliases` is set and
   `gql.execute_single_json` otherwise. Use it for both passes. Leave
   `catalog_activation_execute` at the zero value.
3. `consolidate_serve_darwin.odin`: set `aliases = true` in the `Standalone_Mutation` literal.
4. `catalog_activation_darwin_test.odin`: add the two tests of section 6.
5. `tests/definition_edits/check.py`: rename the parameter `field` of `mutate` to `root`,
   also in its body. All callers pass it by position.
6. `tests/definition_history/check.py`: add `HISTORY_TESTS` with the 13 names. Replace the
   count with a check that no name is missing from the declared tests. Keep running all
   declared tests and keep the `Finished N tests` check.
7. `odin/operator/tests/check.py`: wrap the scratch directory in `os.path.realpath`. Print
   the output when `documented init` fails. Add the link refusal after the stale writer
   check. Do not teach `odin/localconfig` to follow `/var`.
8. Run the safety check with `--base 0722df6`.
9. Run the four tasks with at most two at a time and `-o:none`, leaving `TMPDIR` at the
   macOS default, as land-2 did. Do not unset it: 94 catalog tests need it. Run them all a
   second time with other load on the machine.
10. Run `verify:workflow-consolidation` and `verify:graphql-catalog-roots`, which share the
    changed code. Then run `verify:check-modes`, `verify:safety` and `verify:packages`.
11. Record exit codes and log paths. Do not delete an assertion, widen an accepted result or
    skip a case.

## 9. Evidence so far

Runs of the whole task in the scratch copy with the prototype, `-o:none`, two at a time:

| Task | Exit | Seconds |
| --- | --- | --- |
| `verify:definition-edits` | 0 | 106 |
| `verify:definition-history` | 0 | 139 |
| `verify:legacy-profile` | 0, 0 | 52, 59 |
| `verify:workflow-activation` | 0 | 132 |
| `verify:workflow-consolidation` | 0 | 104 |
| `verify:graphql-catalog-roots` | 0 | 101 |
| `verify:check-modes`, `verify:safety`, `verify:packages` | 0 | |

An earlier `verify:workflow-activation` run failed because `TMPDIR` was unset by mistake. The
two definition tasks ran before the Odin tests and the link refusal were added; neither
runs that code. Comments were added to the patch after the last runs, and only
`odin check` ran on them.

## 10. Left open

* Implemented in the checkout. The four repaired tasks passed twice each at load averages of
  about 17 to 36. `verify:legacy-profile` ran with `TMPDIR` behind a link inside the job's
  scratch directory, not under the macOS `/var` default.
* The speed build (`ODIN_CHECK_RELEASE=1`) and the full `mise run test` were not run.
* `workflow serve --catalog --lifecycle` is the alias-compatible shared endpoint and keeps
  `execute_json`. It has its own route and does not change. `verify:catalog-lifecycle` was
  not run here.
* `odin/configtoml` trusts the system links `/var` and `/tmp`, and `odin/localconfig` does
  not. Both follow their own contracts. A common rule would be a separate decision.
