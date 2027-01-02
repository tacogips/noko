# Parallel feature runs

## Contract for review

One foreground command prepares one private checkout per independent feature
at the same committed revision. Each feature gets at most one attempt.
Every accepted candidate still needs separate review for integration.

```sh
python3 -B scripts/migration/parallel.py --jobs 2 graphql-runtime quota-operator
python3 -B scripts/migration/parallel.py --prepare-only graphql-runtime quota-operator
```

From the Noko root, require one or more distinct exact names from
`features.FEATURES`. Default to two workers. Use `--jobs 1` to serialize.
Require a positive decimal integer and cap active workers at the number of
features. Reject repeated options, abbreviations, unknown names and malformed
arguments before creating any directories or definitions. Help has no effects.

## Snapshot and isolation

1. Resolve the canonical source and capture `HEAD^{commit}` once. Use only
   committed inputs, including the runner and feature catalog. Fail if the
   selected tooling differs from the snapshot. Leave unrelated local changes
   alone. Pass paths as individual arguments, including paths with spaces.
2. Resolve `python3 -B scripts/odin_paths.py` in the source and each candidate
   before any HOME change. Preserve the absolute configured build root.
   Allocate a fresh private batch below the source build directory and reserve
   a separate `<feature>/noko` destination for each job. Record the SHA and
   all destinations before cloning. Reject existing destinations, path
   escapes, aliases and build storage inside the source tree.
3. Clone locally with `--shared --no-checkout --no-tags` and detach at the
   captured SHA. Read mode 160000 entries with `git ls-tree -rz` at each
   pinned commit. Recurse from the matching local directory in the source
   parent into the corresponding empty slot in the candidate parent.
   Require a distinct repository rooted at each expected source path and
   the exact commit locally. Reject missing pins, symlink escapes and cycles.
   Disable automatic recursion and network access. Never follow remote URLs,
   copy working files or depend on the submodule's current HEAD. Check every
   detached SHA and clean recursive status including untracked files before
   running candidate code. Shared clones depend on retained source objects.
4. Use the pinned mise tools. Scope any required trust to the exact private
   checkout of the reviewed revision in its child environment. Fail closed
   on unexpected settings. Never install tools, change persistent trust,
   global Git settings or user permissions. Give each child its own cwd and
   environment. Set TMPDIR, TMP and TEMP to a fresh `run.XXXXXXXX` under its
   resolved build directory. Remove only owned scratch on exit.
5. Use candidate-local `features.prepare_output` and verify the physical
   `.raven` against the pinned helper. Reject shared output with the source
   or any sibling before launching models. Keep generated evidence under
   candidate `.raven` with separate definitions, sessions, logs and artifacts.
   Never change the source checkout, stage work, commit, push or merge.

## Execution and evidence

Complete isolation checks for the batch before any live launch. For
`--prepare-only`, use a separate Python process in each candidate to call
its own `features.materialize` and `features.validate_bundle` for the selected
name in a fresh private run directory. This checks policy and invokes real
`riela workflow validate` on the emitted bundle. Record its exact path.
Never start a workflow or model. Only successful validation means prepared.

For live jobs, bound concurrent foreground children with a small pool.
Run `python3 -B scripts/migration/features.py --run <feature>` in each
candidate. This command owns locking, validation of the live definition,
review, proof, verification and acceptance. Use its terminal success and
matching accepted result only. Never infer acceptance from Riela completion,
an earlier validation or partial output. A failed job leaves siblings running.
Do not retry. On interruption stop dispatch, terminate owned child groups,
escalate if needed and reap them before returning. Mark unfinished jobs
cancelled and preserve completed outcomes.

Print the batch record path immediately. Update that record atomically per
transition through one writer. Show each feature's state, workspace, validated
bundle, private run directory, session when available, exit status and complete
log paths. Capture child output separately even on early failure. Preserve
partial evidence and identify missing results explicitly. Never log environment
secrets. Return zero only if every requested job reached the requested state.
List accepted candidates awaiting integration. Retain every workspace.

## Acceptance plan

Limit implementation to new `scripts/migration/parallel.py`,
`scripts/migration/test_parallel.py` and a short section in the adjacent
README. Preserve all feature definitions, seven checked-in workflows, ten
generated jobs, role policy and existing proof and verification gates.

- Offline unittests reject invalid requests before allocation. Use local Git
  fixtures under paths with spaces, nested pins behind newer checkouts,
  changed source HEAD after capture, staged, dirty, ignored and untracked
  files. Assert exact clean candidates and unchanged source state. Exercise
  missing pins, unsafe destinations and shared Raven output.
- Use controlled children and a bounded barrier to prove two jobs overlap,
  a third waits and serial mode peaks at one. Fail one overlapping worker
  and check sibling success, distinct paths, retained evidence and no retry.
  Cover cancellation, reaping, incomplete results and validator failure.
  Assert selected validation paths and no model launch. Use no credentials,
  paid agents or network.
- The verify node alone records terminal statuses and complete log paths
  for the commands below. A truncated log leaves the check open.

```sh
git diff --check HEAD
python3 -B scripts/check-workflow-roles.py
python3 -B -m unittest discover -s scripts/migration -p test_parallel.py -v
python3 -B scripts/migration/parallel.py --help
```

After the tooling is committed, verification separately runs the prepare-only
example against the real checkout. Inspect both detached revisions, recursive
pins, distinct Raven homes and Riela validation logs for the reported bundles.
Confirm no workflow ran and the source stayed unchanged.
