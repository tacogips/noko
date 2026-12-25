# Noko check modes

Decision by the user (2026-12-25): optimized builds are for the release check only.
By default every check compiles and runs with `-o:none`. `ODIN_CHECK_RELEASE=1`
runs exactly what runs today. The base is commit `87ed07e`.

## Current gap

Nothing in the repository reads `ODIN_CHECK_RELEASE`. The modes are private
constants in about 230 files:

- 117 shell loops `for mode in none speed`, for example `mise.toml:290` in
  `verify:discovery`, and seven scripts in `tests/cli_verification/`. Three more
  loops use `-debug -o:speed` (`mise.toml:498`, `mise.toml:2033`,
  `scripts/check-noko.sh:99`) and one uses `debug speed fault` (`mise.toml:2430`).
- About 170 Python loops and tables, for example `odin/agentquota/check.py:37`,
  `tests/web_reads/check.py:24` and `tests/window_verification/plan.py:8`.
- Replays, fixtures and mutants built once with `-o:speed`, for example
  `tests/knowledge/check.py:154` and `mise.toml:438`.
- 48 tasks depend on the product build `build:noko` (`mise.toml:260`, `-o:speed`).
  Only 12 scripts or tasks read `.raven/bin/noko`. The other tasks wait for it only.
- About 320 compile commands with no mode flag (237 Python, 81 shell), for example
  `odin/flowapi/check.py:247`. `odin help build` says the default is `-o:minimal`,
  or `-o:none` with `-debug`. So these are not `-o:none` today.
- Five mode tables whose checked entry has no flag, `("debug", [])`, so it is `-o:minimal`
  today: `odin/agentusage/check.py:192` and `:283`, `tests/partial_budget/check.py:194`,
  `odin/runprogress/check.py:192` and `odin/recovery/check.py:125`. An `ast` scan of every
  tracked Python file found no other.

Some work runs only in the optimized pass. Dropping that pass without care would
drop the work. The full list is in "Work that only the optimized pass does today".

## User journey

1. `mise run test`, or any `verify:` task: one mode, `-o:none`. Output says one mode.
2. `mise run test:release`, or `ODIN_CHECK_RELEASE=1 mise run verify:topics`: the
   commands of today, both modes.
3. `ODIN_CHECK_RELEASE=yes mise run verify:topics`: exit 2 before any compile, with
   `ODIN_CHECK_RELEASE must be 1, or unset or empty, got 'yes'`.
4. `mise run build:noko`: unchanged, `-o:speed`.

## Invariants

- I1. Unset or empty means default. `1` means release. Every other value is an error.
- I2. Default: no check compiles with `-o:speed`, `-o:size`, `-o:aggressive` or
  `-o:minimal`, written or implied.
- I3. Release: each script issues the compile and run commands of `87ed07e`, in the
  same order. The proof is in acceptance test A4.
- I4. No replay, seed, sanitizer run, mutation control or assertion leaves the default
  run. The only release-only parts are comparisons between two modes and a second
  pass of work that the `-o:none` pass already does.
- I5. A mode list is never empty, and printed mode counts come from the modes that ran.
- I6. Product builds that a user starts keep their mode. No check changes
  `.raven/bin/noko` in the default run.

Lean and Quint add nothing here. The state is one two-valued setting, and A1 tests
every class of input.

## The helper

It has two forms with one contract. No Odin package, import or product file changes.

`scripts/check_modes.py` (standard library only, no output on import):

```python
VARIABLE = "ODIN_CHECK_RELEASE"
def release() -> bool            # I1. An invalid value prints the error and exits 2.
def select(entries)              # Tuple, list or dict of modes. Release: the same object.
                                 # Default: same type without the optimized entries.
def tool() -> str                # "-o:speed" in release, "-o:none" by default.
def plain() -> list[str]         # [] in release, ["-o:none"] by default.
def last(checked="none") -> str  # "speed" in release, `checked` by default.
def path(builds, label)          # builds[label] in release, "" by default.
def given(entries)               # Drops entries whose paths are all "". For child scripts.
def noko() -> Path               # ROOT/.raven/bin/noko in release, ROOT/.raven/check/noko by default.
def describe(ran=None) -> str    # "1 mode (none)" or "2 modes (none, speed)", from `ran` if given.
```

- An entry's label is the string itself, the first item of a tuple, or the dict key.
  It is optimized when it is `speed` or `-o:speed`, or ends in `-speed`.
- `select` raises `ValueError` if there is no optimized entry (wrong use) or if nothing
  remains. An entry of `given` may be one `str` or path object. `given` raises if nothing remains or if one entry mixes empty and nonempty paths.
- `release()` reads the environment on each call, so tests can set it.

`scripts/check-modes.sh`, sourced as `. scripts/check-modes.sh`. It uses `case` only and
starts no process:

| Variable | Default | Release |
| --- | --- | --- |
| `check_release` | empty | `1` |
| `check_modes` | `none` | `none speed` |
| `check_flags` | `-debug` | `-debug -o:speed` |
| `check_tool` | `none` | `speed` |
| `check_plain` | `-o:none` | empty |
| `check_noko` | `.raven/check/noko` | `.raven/bin/noko` |

An invalid value prints the same error and exits 2. `/bin/sh -u` stops on an unset
variable in a `for` list, and a missing sourced file ends the shell. I checked both.

### Who decides

The script that compiles reads the environment through the helper. A child script that
receives binaries decides from its arguments, because many parents pass a reduced
environment. Shell has two forms:

- The child takes any number of binaries. Pass nothing:
  `check.py "$work/none/noko" ${check_release:+"$work/speed/noko"}`. This expands to no
  word by default and to one word in release, also when the path has spaces (checked).
- The child has fixed positions. Pass an empty argument, which keeps the positions:
  `check.py "$work/none/noko" "${check_release:+$work/speed/noko}" "$work/driver"`.
  The child wraps its label table in `check_modes.given(...)`. A child that tests an exact
  `len(argv)` has fixed positions, also when the optimized build comes last.

A Python parent keeps its builds in a dict keyed by mode. It compares `len(builds)` with the
number of selected modes, never with 2, and fails if they differ. It passes fixed positions with
`check_modes.path(...)` and never spreads a list into them. A child resolves a path only if it is
not empty, because `Path("").resolve()` is the working directory.

A command names its mode once. Odin refuses a second `-o:` with `Previous flag set: 'o'`. A
wrapper that forwards `"$@"` gets the mode from its callers and adds no `$check_plain`.

## The product build as an input

New task `build:noko-check` replaces `build:noko` in the `depends` of all 48 checks that
name it, and `build:noko-storage` in `verify:custom-models` and `verify:full-access`.
`build:noko` itself does not change.

```toml
[tasks."build:noko-check"]
depends = ["builds:prepare", "build:hako-sqlite", "build:http-tls"]
description = "Build the noko command and storage worker that checks run: -o:none, or the product build with ODIN_CHECK_RELEASE=1"
run = '''
set -eu
. scripts/check-modes.sh
if [ -n "$check_release" ]; then
  mise run --skip-deps build:noko-storage
  mise run --skip-deps build:noko
  exit 0
fi
mkdir -p .raven/check
work=$(mktemp -d .raven/noko-check.XXXXXXXX)
odin build odin/cmd/noko-storage -vet -vet-packages:main,storage -o:none -out:"$work/noko-storage"
odin build odin/cmd/noko -vet -vet-packages:SAME_LIST_AS_BUILD_NOKO -o:none -out:"$work/noko"
mv -f "$work/noko-storage" .raven/check/noko-storage
mv -f "$work/noko" .raven/check/noko
rmdir "$work"
'''
```

`--skip-deps` matters: a nested run with dependencies would rebuild the SQLite and TLS
archives while other tasks link them. The static check compares the two `-vet-packages`
lists. `verify:native-journeys` keeps `wait_for = ["build:noko"]` and adds
`"build:noko-check"`.

## Checks about the optimized build

| Subject | Default | Release | Reason |
| --- | --- | --- | --- |
| `tests/noko_artifact/check.py`, fixtures and wiring | runs | runs | It uses a fake compiler. `-o:speed` is test data. |
| Same file, `real_consumers` (two real `-o:speed` builds) | prints `real consumers: release run only` | runs | Reuse of the optimized product is the subject. |
| `scripts/noko_artifact.py` | falls back for `-o:none` | shares `-o:speed` | No change. It parses the flag. |
| `tests/cli_verification/check.py`, `tests/window_verification/check.py` | plans for both settings | same | They test command lists and compile nothing. |
| Comparisons of debug and speed output | not run, not claimed | run | They need two builds. |
| `tests/native_parity`, untouched release paths | runs | runs | It only reads `.raven/bin/noko`. |

I found no benchmark. Time limits in process tests already pass on the debug pass, except
in the speed-only stages below.

## Work that only the optimized pass does today

In the default run this work moves to the `-o:none` binary. In release it does not change.

| Site | Work | Edit |
| --- | --- | --- |
| `tests/documentcli/check.py:262` | cancellation section, 190 MB input | `label == check_modes.last()` |
| `tests/documentcli/check.py:287`, `:298` | golden control, pristine rerun | `binaries[check_modes.last()]` |
| `tests/connectorhost/check.py:282` | pristine rerun | `binaries[check_modes.last()]` |
| `tests/topiccli/cli_check.py:839` | 1024-request capacity case | `MODE == check_modes.last()`. Its parent passes the full environment |
| `tests/retrieval/check.py:128` | SQLite symbol check | `mode == check_modes.last()` |
| `odin/flowapi/check.py:646`, `:974` | loopback and slow-peer stages | `build_cli(check_modes.last("debug"))` |
| `odin/planhost/tests/check.py:245` | the whole CLI journey after the builds | `binaries[check_modes.last("debug")]` |
| `mise.toml:4898` (`verify:legacy-profile`) | the only root discovery check there | `"$work/noko-$check_tool"` |
| `mise.toml:4997` (`verify:model-discovery`) | removed model names are not in the binary | `names_check.py --binary "$d/noko-$scanned"`, see below |
| `mise.toml:3517` (`verify:manager-control`) | `otool` link check | `"$work/manager-$check_tool/noko"` |
| `tests/codex_route/check.py:131` | the only process build | `check_modes.tool()` |
| Tasks that pass `.raven/bin/noko` | all process checks | `"$check_noko"` or `check_modes.noko()` |

`odin/runstate/reconcile_check.py:213-221` replays the 1000 seeds a second time through
`-o:speed`. The debug build already replays them at line 205, so this block goes under
`if check_modes.release():`.

`verify:model-discovery` builds `noko-debug` and `noko-speed`, not `noko-none`. Its script
sets `scanned=debug`, and `scanned=speed` inside the release guard.

These passes already have a checked twin, so they are release-only and go inside
`if [ -n "$check_release" ]; then ... fi`. Do not point them at `$check_tool`, or the
default run does the same work twice:

| Site | Release-only lines | Checked twin that stays |
| --- | --- | --- |
| `verify:workflow-usage` | `mise.toml:772` build, `:775` check | `:771`, `:774` |
| `verify:root-result` | `mise.toml:822` check | `:821`. The loop still builds `noko-none` for the fixture |
| `verify:storage-soko` | `mise.toml:2359` run on `--bin-dir .raven/bin`, unchanged | the `$work/none` pair one line above |
| `verify:worker-placement` | `mise.toml:1691` build | `:1690` |
| `verify:providers` | `mise.toml:3280` build | `:3279` |
| `verify:model-list` | `mise.toml:3316` and `:3318` builds | `:3315`, `:3317` |
| `verify:model-discovery` | `mise.toml:4995` build | `:4994` |
| `verify:custom-models` | `mise.toml:5032` build | `:5031` |

In `odin/planhost/tests/check.py:272-273` two probes repeat on the debug binary what the
main journey does. They go under `if len(binaries) > 1:`.

A failure here in one mode only is a finding. Record the task, the case and both results
in the implementation report. Do not raise a limit or skip the case to hide it.

## Tasks

In every row "Default" and "Release" are the modes of the code that the task compiles.
"minimal" is the compiler's mode when no flag is given. Classes:

- L: loops over both modes. T: also builds tools with `-o:speed`, which use `tool()`.
- F: also has commands without a mode flag, which use `plain()`.
- N: depends on `build:noko` today, and on `build:noko-check` after this change.
- P: product build. R: builds the Raven tools or examples, stays (see "Left open").
- Q: `-o:none` only today. S: see "Checks about the optimized build".

A script generated this table from `mise.toml` and the scripts each task reaches. It can
miss a mode that a script receives through an import. The static check decides, not the
table. Tasks that compile nothing are not listed.

| Task | In `test` | Default | Release | Class |
| --- | --- | --- | --- | --- |
| `build:cli` | yes | minimal | minimal | R |
| `build:noko` | no | speed | speed | P |
| `build:noko-storage` | no | speed | speed | P |
| `noko:raven-bootstrap` | no | minimal | minimal | R |
| `test` | no | minimal | minimal | R |
| `test:adapter` | yes | none | none, speed, minimal | LTF |
| `test:adapter-consumer` | yes | none | none, speed | L |
| `test:agentpolicy` | yes | none | none, speed, minimal | LF |
| `test:agentquota` | yes | none | none, speed | L |
| `test:agentusage` | yes | none | none, speed, minimal | LTF |
| `test:aicli` | yes | none | none, speed, minimal | LTF |
| `test:catalog` | yes | none | none, speed, minimal | LF |
| `test:cliargs` | yes | none | none, speed, minimal | LTF |
| `test:codex-route` | yes | none | none, speed, minimal | LTF |
| `test:flowapi` | yes | none | none, speed, minimal | LTF |
| `test:flowgraph` | yes | none | none, speed, minimal | LTF |
| `test:flowplan` | yes | none | none, speed, minimal | LF |
| `test:flowrun` | yes | none | none, speed | LT |
| `test:itf` | no | minimal | minimal | R |
| `test:launch-profiles` | no | none | none, speed, minimal | LTF |
| `test:miko` | yes | none | none, speed, minimal | LF |
| `test:model-switch` | no | none | none, speed, minimal | LTF |
| `test:pdfcli` | yes | none | none, speed, minimal | LTF |
| `test:planhost` | yes | none | none, speed, minimal | LTF |
| `test:quint` | no | minimal | minimal | R |
| `test:review-gate` | yes | none | none, minimal, speed | FN |
| `test:runhost` | yes | none | none, speed, minimal | LTF |
| `test:runstate` | yes | none | none, speed | L |
| `test:runstore` | yes | none | none, speed | L |
| `test:tui` | yes | none | none, minimal | F |
| `test:usage-route` | yes | none | none, speed | L |
| `test:window-quick` | no | none | none | Q |
| `verify:agent-hook-events` | yes | none | none, speed, minimal | LTF |
| `verify:answer-cross` | yes | none | none, speed, minimal | LTF |
| `verify:anydoc` | yes | none | none, speed | LT |
| `verify:auth-users` | yes | none | none, speed, minimal | LF |
| `verify:board-links` | yes | none | none, speed | LT |
| `verify:board-operations` | yes | none | none, speed | LTN |
| `verify:cache-maintenance` | yes | none | none, speed, minimal | LTF |
| `verify:catalog-admission` | yes | none | none, speed | L |
| `verify:catalog-durable` | yes | none | none, speed | L |
| `verify:catalog-lifecycle` | yes | none | none, speed | L |
| `verify:claim-transfer` | yes | none | none, speed, minimal | LTFN |
| `verify:cli-matrix` | yes | none | none, speed, minimal | LTF |
| `verify:configuration-admin` | yes | none | none, speed, minimal | LF |
| `verify:configuration-owner` | yes | none | none, speed, minimal | LF |
| `verify:configuration-profiles` | yes | none | none, speed, minimal | LF |
| `verify:connector-host` | yes | none | none, speed | LTN |
| `verify:console-observation` | yes | none | none, speed, minimal | LF |
| `verify:container-ops` | yes | none | none, speed | LT |
| `verify:container-registry` | yes | none | none, speed | LT |
| `verify:custom-models` | yes | none | none, speed, minimal | LTFN |
| `verify:default-root` | yes | none | none, speed | LT |
| `verify:definition-edits` | yes | none | none, speed, minimal | LTF |
| `verify:definition-history` | yes | none | none, speed, minimal | LTF |
| `verify:derived-finalize` | yes | none | none, speed | LTN |
| `verify:direct-run` | yes | none | none, speed | L |
| `verify:discovery` | yes | none | none, speed, minimal | LFN |
| `verify:doctor-storage` | yes | none | none, speed, minimal | LTFN |
| `verify:document-operator` | yes | none | none, speed | LTN |
| `verify:durable-plan` | no | none | none, speed, minimal | LTF |
| `verify:durable-routes` | no | none | none, speed, minimal | LTF |
| `verify:durable-window` | no | none | none, speed | L |
| `verify:environment-live` | yes | none | none, speed, minimal | LTF |
| `verify:event-delivery` | yes | none | none, speed, minimal | LTFN |
| `verify:event-occurrence` | yes | none | none, speed, minimal | LTFN |
| `verify:event-reconcile` | yes | none | none, speed, minimal | LTFN |
| `verify:event-reply-reads` | yes | none | none, speed, minimal | LFN |
| `verify:event-schedules` | yes | none | none, speed, minimal | LTFN |
| `verify:event-validation` | yes | none | none, speed, minimal | LF |
| `verify:events-emit-serve` | yes | none | none, speed, minimal | LFN |
| `verify:fanout-window` | no | none | none, speed | L |
| `verify:full-access` | yes | none | none, speed | LN |
| `verify:gc-sweep` | yes | none | none, speed, minimal | LTFN |
| `verify:git-finalize` | yes | none | none, speed | LTN |
| `verify:graphql-answer-task` | yes | none | none, speed, minimal | LF |
| `verify:graphql-catalog-roots` | yes | none | none, speed | L |
| `verify:graphql-configuration` | yes | none | none, speed, minimal | LF |
| `verify:graphql-console-inventory` | yes | none | none, speed, minimal | LF |
| `verify:graphql-control` | yes | none | none, speed, minimal | LFN |
| `verify:graphql-definition-contracts` | yes | none | none, speed, minimal | LTF |
| `verify:graphql-diff` | yes | none | none, speed, minimal | LF |
| `verify:graphql-document` | yes | none | none, speed, minimal | LTF |
| `verify:graphql-events` | yes | none | none, speed, minimal | LTFN |
| `verify:graphql-launch` | yes | none | none, speed, minimal | LFN |
| `verify:graphql-loop-views` | yes | none | none, speed, minimal | LF |
| `verify:graphql-manager` | yes | none | none, speed, minimal | LFN |
| `verify:graphql-models` | yes | none | none, speed, minimal | LTFN |
| `verify:graphql-operations` | yes | none | none, speed, minimal | LFN |
| `verify:graphql-public-catalog` | yes | none | none, speed, minimal | LTF |
| `verify:graphql-public-config` | yes | none | none, speed, minimal | LTFN |
| `verify:graphql-public-console` | yes | none | none, speed, minimal | LTF |
| `verify:graphql-public-dispatch` | yes | none | none, speed, minimal | LTF |
| `verify:graphql-public-sessions` | yes | none | none, speed, minimal | LTF |
| `verify:graphql-rerun` | yes | none | none, speed, minimal | LTFN |
| `verify:graphql-runtime` | yes | none | none, speed, minimal | LFN |
| `verify:graphql-runtime-catalog` | yes | none | none, speed, minimal | LF |
| `verify:graphql-session-manager-cli` | yes | none | none, speed, minimal | LFN |
| `verify:graphql-session-mutations` | yes | none | none, speed, minimal | LFN |
| `verify:graphql-session-snapshot` | yes | none | none, speed, minimal | LFN |
| `verify:graphql-session-views` | yes | none | none, speed, minimal | LTFN |
| `verify:graphql-web-host` | yes | none | none, speed, minimal | LTF |
| `verify:graphql-work` | yes | none | none, speed, minimal | LFN |
| `verify:graphql-work-control` | yes | none | none, speed, minimal | LTFN |
| `verify:graphql-work-detail` | yes | none | none, speed, minimal | LFN |
| `verify:hook-intake` | yes | none | none, speed, minimal | LTFN |
| `verify:http-turns` | yes | none | none, speed, minimal | LF |
| `verify:instance-console` | yes | none | none, speed, minimal | LF |
| `verify:instance-graphql-legacy` | yes | none | none, speed, minimal | LTF |
| `verify:instruction-inbox` | yes | none | none, speed, minimal | LTF |
| `verify:knowledge` | yes | none | none, speed, minimal | LTF |
| `verify:knowledge-operations` | yes | none | none, speed, minimal | LTFN |
| `verify:knowledge-operator` | yes | none | none, speed | LT |
| `verify:legacy-memory` | yes | none | none, speed | LT |
| `verify:legacy-profile` | yes | none | none, speed, minimal | LF |
| `verify:legacy-sessioncli` | yes | none | none, speed, minimal | LF |
| `verify:legacy-workflowcli` | yes | none | none, speed, minimal | LTF |
| `verify:local-cursor` | yes | none | none, speed, minimal | LF |
| `verify:local-package-contracts` | yes | none | none, speed, minimal | LF |
| `verify:local-plugin-lifecycle` | yes | none | none, speed, minimal | LF |
| `verify:localconfig` | yes | none | none, speed, minimal | LF |
| `verify:loop-baseline` | yes | none | none, speed | LT |
| `verify:loop-cli` | yes | none | none, speed, minimal | LTF |
| `verify:loop-ops` | yes | none | none, speed, minimal | LTF |
| `verify:mail-collection` | yes | none | none, speed | LT |
| `verify:manager-control` | yes | none | none, speed, minimal | LFN |
| `verify:memory-history` | yes | none | none, speed, minimal | LTF |
| `verify:memory-records` | yes | none | none, speed | LT |
| `verify:memory-retention` | yes | none | none, speed, minimal | LTF |
| `verify:memory-snapshots` | yes | none | none, speed, minimal | LTF |
| `verify:mesh-drone-ops` | yes | none | none, speed | LT |
| `verify:mesh-local` | yes | none | none, speed | LT |
| `verify:model-discovery` | yes | none | none, speed, minimal | LTF |
| `verify:model-list` | yes | none | none, speed, minimal | LTF |
| `verify:monitor-usage` | yes | none | none, speed, minimal | LTF |
| `verify:native-journeys` | yes | none | none, speed | L |
| `verify:node-catalog` | yes | none | none, speed | LT |
| `verify:noko-build-reuse` | yes | none (fake compiler) | speed | S |
| `verify:operator-gaps` | yes | none | none, speed, minimal | LFN |
| `verify:package-lifecycle` | yes | none | none, speed, minimal | LF |
| `verify:package-publish` | yes | none | none, speed, minimal | LF |
| `verify:package-store-sync` | yes | none | none, speed, minimal | LF |
| `verify:partial-budget` | yes | none | none, speed, minimal | LTF |
| `verify:pdf-inspection` | yes | none | none, speed, minimal | LTF |
| `verify:pdf-outline` | yes | none | none, speed, minimal | LTF |
| `verify:plan-questions` | no | none | none, speed, minimal | LTF |
| `verify:plugin-exec-acquire` | yes | none | none, speed, minimal | LF |
| `verify:plugin-owner-policy` | yes | none | none, speed | LT |
| `verify:progress-cuts` | yes | none | none, speed, minimal | LTF |
| `verify:prompt-admission` | yes | none | none, speed | L |
| `verify:prompt-park` | yes | none | none, speed | LT |
| `verify:prompt-receipt` | yes | none | none, speed | LT |
| `verify:prompt-route` | yes | none | none, speed | L |
| `verify:prompt-stress` | yes | none | none, speed | L |
| `verify:prompt-turns` | yes | none | none, speed | LT |
| `verify:protocol-routes` | yes | none | none, speed, minimal | LF |
| `verify:provider-transport` | yes | none | none, speed | LT |
| `verify:providers` | yes | none | none, speed, minimal | LTF |
| `verify:quota-operator` | yes | none | none, speed | LTN |
| `verify:record-versions` | yes | none | none, speed | LT |
| `verify:recovery` | yes | none | none, speed, minimal | LTF |
| `verify:rerun-blocker` | yes | none | none, speed, minimal | LTF |
| `verify:rerun-evidence` | yes | none | none, speed, minimal | LF |
| `verify:research-threads` | yes | none | none, speed, minimal | LTF |
| `verify:retrieval` | yes | none | none, speed | LT |
| `verify:review-joint` | yes | none | none, speed | L |
| `verify:review-persist` | yes | none | none, speed | LT |
| `verify:review-skip` | yes | none | none, speed | L |
| `verify:review-targets` | yes | none | none, speed | L |
| `verify:root-result` | yes | none | none, speed, minimal | LF |
| `verify:routines` | yes | none | none, speed, minimal | LF |
| `verify:run-family` | yes | none | none, speed | LT |
| `verify:run-identity` | yes | none | none, speed, minimal | LF |
| `verify:run-progress` | no | none | none, speed, minimal | LTF |
| `verify:run-reconcile` | yes | none | none, speed | LT |
| `verify:run-wait` | no | none | none, speed, minimal | LTF |
| `verify:search-index` | yes | none | none, speed | LTN |
| `verify:search-operator` | yes | none | none, speed | LTN |
| `verify:serve-selection` | yes | none | none, speed, minimal | LF |
| `verify:service-generation` | yes | none | none, speed, minimal | LFN |
| `verify:service-keys` | yes | none | none, speed, minimal | LFN |
| `verify:service-manifest` | yes | none | none, speed | L |
| `verify:service-records` | yes | none | none, speed, minimal | LTF |
| `verify:session-activity` | yes | none | none, speed, minimal | LFN |
| `verify:session-activity-delivery` | yes | none | none, speed, minimal | LFN |
| `verify:session-command-parity` | yes | none | none, speed, minimal | LFN |
| `verify:session-diff` | yes | none | none, speed, minimal | LTF |
| `verify:session-directory` | yes | none | none, speed, minimal | LTF |
| `verify:session-events` | yes | none | none, speed | LT |
| `verify:session-handover` | yes | none | none, speed | LT |
| `verify:session-maintenance` | yes | none | none, speed, minimal | LF |
| `verify:session-reports` | yes | none | none, speed, minimal | LFN |
| `verify:single-node-execution` | yes | none | none, speed, minimal | LF |
| `verify:single-step` | yes | none | none, speed | L |
| `verify:specialist-catalog` | yes | none | none, speed, minimal | LF |
| `verify:specialist-lifecycle` | yes | none | none, speed, minimal | LF |
| `verify:standalone-profiles` | yes | none | none, speed, minimal | LF |
| `verify:storage-compact` | yes | none | none, speed, minimal | LTFN |
| `verify:storage-soko` | yes | none | none, speed, minimal | LTFN |
| `verify:task-attempts` | yes | none | none, speed, minimal | LF |
| `verify:task-command-parity` | yes | none | none, speed, minimal | LF |
| `verify:task-handover-packets` | yes | none | none, speed, minimal | LF |
| `verify:task-reconcile` | yes | none | none, speed, minimal | LF |
| `verify:task-transfer` | yes | none | none, speed, minimal | LF |
| `verify:terminal-control` | yes | none | none, speed | LT |
| `verify:terminal-input` | yes | none | none, speed | LT |
| `verify:topic-control` | yes | none | none, speed | LT |
| `verify:topic-delegation` | yes | none | none, speed, minimal | LTF |
| `verify:topic-repository-policy` | yes | none | none, speed | LT |
| `verify:topics` | yes | none | none, speed | LT |
| `verify:voice-input-lifecycle` | yes | none | none, speed, minimal | LTF |
| `verify:web-auth-accounts` | yes | none | none, speed, minimal | LF |
| `verify:web-auth-device` | yes | none | none, speed, minimal | LTF |
| `verify:web-bootstrap` | yes | none | none, speed, minimal | LTF |
| `verify:web-console-reads` | yes | none | none, speed, minimal | LTF |
| `verify:web-editor` | yes | none | none, speed, minimal | LTF |
| `verify:web-instance-actions` | yes | none | none, speed, minimal | LTF |
| `verify:web-settings` | yes | none | none, speed, minimal | LTF |
| `verify:windows` | yes | none | none, speed, minimal | LTF |
| `verify:work-deliverables` | yes | none | none, speed | L |
| `verify:work-handover` | yes | none | none, speed | L |
| `verify:work-operator` | yes | none | none, speed | LT |
| `verify:work-tree` | yes | none | none, speed | LT |
| `verify:workboard` | yes | none | none, speed | LT |
| `verify:worker-placement` | yes | none | none, speed | LT |
| `verify:worker-settings` | yes | none | none, speed, minimal | LTF |
| `verify:workflow-activation` | yes | none | none, speed, minimal | LF |
| `verify:workflow-consolidation` | yes | none | none, speed | L |
| `verify:workflow-copy` | yes | none | none, speed, minimal | LF |
| `verify:workflow-definition-cli` | yes | none | none, speed, minimal | LTF |
| `verify:workflow-description` | yes | none | none, speed, minimal | LTF |
| `verify:workflow-http` | yes | none | none, speed, minimal | LTF |
| `verify:workflow-instances` | yes | none | none, speed, minimal | LF |
| `verify:workflow-library` | yes | none | none, speed | L |
| `verify:workflow-manifest` | yes | none | none, speed, minimal | LF |
| `verify:workflow-register` | yes | none | none, speed, minimal | LF |
| `verify:workflow-usage` | yes | none | none, speed, minimal | LTF |

New tasks: `build:noko-check` (N, above), `verify:check-modes` (compiles nothing) and
`test:release`.

## New tasks and the static check

```toml
[tasks."verify:check-modes"]
description = "Check that only the release run compiles optimized code: the mode helper in both forms, every check command, and controls"
run = "python -B scripts/verify_check_modes.py"

[tasks."test:release"]
description = "Run the whole suite in both compile modes, -o:none and -o:speed"
env = { ODIN_CHECK_RELEASE = "1" }
run = "mise run test"
```

`verify:check-modes` joins the `depends` of `test`. `test:release` must not. The nested
`mise run` is needed: mise does not give a task's `env` to its dependencies, and does give
it to a nested run (both checked with mise 2026.11.12).

`scripts/verify_check_modes.py` reads tracked and untracked `*.py`, `*.sh` and `mise.toml`.
It skips `vendor`, `docs`, `.riela`, `.agents`, `.claude` and `.codex`. Python goes through
`ast` and docstrings are ignored. Each problem prints `path:line: rule: text`, or the task
name for `mise.toml`.

| Rule | Python | Shell and `mise.toml` |
| --- | --- | --- |
| R1 | no literal `-o:speed`, `-o:size`, `-o:aggressive` or `-o:minimal` outside a `check_modes` call or the body of `if check_modes.release():` | the same outside a comment or the body of `if [ -n "$check_release" ]` |
| R2 | no string `speed`, `-speed` suffix included, outside a `check_modes` call, `if check_modes.release():` or `if len(...) > 1:` | no `speed` word outside `${check_release:+...}`, the body of `if [ -n "$check_release" ]`, or a `speed)` case label |
| R3 | an argv with `"odin", "build"`, `"run"` or `"test"` names a mode: `-o:none`, `-debug`, an `-o:` f-string, `plain()`, `tool()`, or a value the check cannot resolve. Module constants such as `VET` are resolved. Also, in a table passed to `select` whose optimized entry holds an `-o:` flag, every other entry holds `-o:none`, `-debug` or `plain()` | an `odin build`, `run` or `test` line has `-o:`, `-debug`, `$check_plain`, or a variable that the same script sets to one of them |
| R4 | no literal `.raven/bin/noko` | no `.raven/bin/noko`, and no `build:noko` or `build:noko-storage` in the `depends` of a check |
| R5 | a file that uses `check_modes.` imports it | a script that uses `$check_` sources the helper on an earlier line |
| R6 | an argv names its mode once: not two of `-o:`, `plain()` and `tool()`, splatted names included | the same for `-o:`, `$check_plain` and flag variables, and for a wrapper and its call |
| R7 | a collection filled from `select` or `given` is not compared with `len(...) == 2`, not indexed with `[1]` outside `if len(...) > 1:` or a release guard, and not indexed with `% 2` | not applicable |

For R3, a shell wrapper that forwards `"$@"` may leave the mode out if every call names it.
No rule sees whether a parent and its child agree on positions. Test A7 covers that.

The table part of R3 is needed because `*flags` in the argv cannot be resolved. Without it
`("debug", [])` would pass. The body of a guard is its `then` part only, not `else` or
`elif`. A label runs nothing: the loop list and the flag in the arm are still checked.

It also fails when:

- `test` does not depend on `verify:check-modes`, or `test` reaches `test:release`;
- `test:release` does not set the variable to `1`, or another task or `[env]` sets it;
- `build:noko-check` and `build:noko` have different `-vet-packages` lists;
- an exemption matches nothing, or the scan finds fewer than 500 compile commands.

Exemptions are one table of path or task, rule and reason. It starts with `build:noko`,
`build:noko-storage`, `odin`, the class R tasks, `scripts/check_modes.py`,
`scripts/check-modes.sh`, the checker, `scripts/noko_artifact.py`,
`tests/noko_artifact/check.py`, `tests/cli_verification/check.py`,
`tests/window_verification/check.py`, `tests/native_parity/builds.py` (R4 only),
`odin/planhost/tests/test_build_gate.py` (R2 only: expected labels, the compiler is a mock),
`scripts/check-workflow-roles.py` (`speed` is a provider key there) and
`scripts/migration/verify.py` (see "Left open"). Any addition needs a reason in the table
and in the implementation report.

## Acceptance tests

- A1. Helper contract. The checker runs both forms in child processes. The expected
  values are written by hand: unset and `""` give `none`; `1` gives `none speed`; `0`,
  `true`, `yes`, `11` and `" 1"` give exit 2 with the value in the error. It also checks
  that `select(("none",))` and `given((("debug", ""),))` raise.
- A2. Built-in controls. A temporary tree holds one bad file for each rule and form, and
  one clean file. The bad set includes `select((("debug", []), ("speed", ["-o:speed"])))`
  (R3), the same with `()`, `-o:speed` after the `fi` and in the `else` of a release guard
  (R1), and `for build in debug speed fault` (R2). The clean file has `("debug",
  check_modes.plain())`, a guarded `-o:speed` build in both forms, and a `speed)` label.
  The checker must report exactly the bad set. An empty tree must fail.
- A3. Mutation controls on the real tree. Apply each by hand, record the output, restore:
  1. Undo `select` at `odin/agentquota/check.py:37`. Expect R2 with that file and line.
  2. Remove the source line from `test:agentquota`. Expect R5.
  3. Make default `check_modes` return both modes. Expect A1 to fail.
  4. Put `build:noko` back in one check's `depends`. Expect R4.
- A4. Release equals today. A one-off script in the notes directory compares each changed
  file with `git show 87ed07e:FILE`. In Python it replaces helper calls with their release
  values (`select(X)` and `given(X)` with `X`, `tool()` with `"-o:speed"`, `*plain()` with
  nothing, any other `plain()` with `[]`, `last()` with `"speed"`, `path(b, k)` with `b[k]`, and the body of
  `if check_modes.release():` in place), drops the import, and compares `ast.dump`. In shell
  it replaces the variables, drops the source line and the guard lines around a release body. Every remaining difference is
  listed in the report with a reason. Expected: truthful messages, `len(...) > 1` guards,
  the plan functions and `build:noko-check`.
- A5. Command list. The same script prints, for each compile command, the file, line,
  default flags and release flags, to `notes/noko-check-modes/commands.tsv`. Expected: no
  default row has a mode other than `none`, except exempt rows.
- A6. Real runs, at most 2 jobs. `mise run test:agentquota` compiles `none` only.
  `ODIN_CHECK_RELEASE=1 mise run test:agentquota` compiles `none` and `speed`. This is the
  one small optimized package. `ODIN_CHECK_RELEASE=yes mise run test:agentquota` exits
  nonzero and compiles nothing. `python -B odin/planhost/tests/test_build_gate.py` passes with
  the variable unset and with `1`; it compiles nothing. Run in default mode as well: `tests/cli_verification/check.py`,
  `tests/window_verification/check.py`, `verify:retrieval`, `verify:packages` and
  `verify:check-modes`. Read the compile commands from the logs.

- A7. Positions. For each parent that passes builds to a child, run the child with the default
  argument list of its parent, through the default task or with one `-o:none` build. The log must
  show that the child ran its cases. For release, compare the argument list with `87ed07e` using
  stub builds. The report names each pair that did not run.

## Implementation steps

1. Add `scripts/check_modes.py`, `scripts/check-modes.sh` and
   `scripts/verify_check_modes.py` with A1 and A2. Run the checker and keep its first
   report. It is the work list.
2. Write a one-off rewrite script in the notes directory, not in the checkout. It edits by
   `ast` position, so nothing is reformatted:
   - wrap each mode tuple, list or dict in `check_modes.select(...)`;
   - in the five tables with `("debug", [])`, write `("debug", check_modes.plain())`. This is
     `-o:none` by default and `[]` in release, as today;
   - replace a single `"-o:speed"` in a compile command with `check_modes.tool()`;
   - insert `*check_modes.plain()` after the package in commands without a mode. Test an
     argv that is indexed or passed to `insert` by hand (`tests/provider_transport/gate/run.py:87`);
   - after the last top-level import before the first use, add
     `sys.path.append(str(Path(__file__).resolve().parents[N] / "scripts"))` and
     `import check_modes  # noqa: E402`, plus `sys` and `Path` if missing. Use `append`, so
     `scripts/` cannot hide a module next to the test.
3. Edit by hand each row of "Work that only the optimized pass does today" and
   `reconcile_check.py:213`, and guard the release-only lines listed there.
   `odin/planhost/tests/test_build_gate.py` (`mise.toml:661`, in `test:planhost`) mocks the
   compiler, lets build 1 pass, fails build 2 and expects `build-speed`. With one selected
   mode there is no build 2. So `check_failure` runs each of its four failures in both settings
   with `patch.dict(os.environ, ...)`, and fails the last build. Expected values are written by
   hand, not read from the helper:

   | `ODIN_CHECK_RELEASE` | Build calls | Summary line | Launch log |
   | --- | --- | --- | --- |
   | `""` | 1 | `FAIL build-debug: ` | `01-build-debug.log` |
   | `"1"` | 2 | `FAIL build-speed: ` | `02-build-speed.log` |
4. Child scripts with fixed positions use `given`, and their count or access checks accept
   `""`: `tests/run_family`, `service_keys`, `manager_control`, `serve_selection`,
   `graphql_public_catalog`, `graphql_catalog_roots`, `catalog_lifecycle`,
   `workflow_activation`, `workflow_consolidation`, `catalog_admission`, `package_archive/cli.py`,
   `review_joint/joint.py`, `review_skip/process.py`, `event_reconcile/native`,
   `event_delivery`, `event_occurrence`, `event_schedules`, `event_validation`,
   `catalog_durable/{driver,process}_check.py`, `durable_window/{cli,fault,staged}_check.py`,
   `fanout_window`, `worker_placement`, `direct_run/acceptance.py`, `callstep`,
   `service_records/process_check.py`, `model_discovery/check.py`, `custom_models/check.py`, and `review_persist.py`, `review_persist_prod.py` and
   `review_targets.py` in `odin/planhost/tests`, and `odin/sessiondiff/tests/cli.py`. Also
   `storage_compact` and `event_reply_reads`. `web_auth_device/check.py` accepts one or two
   builds, and its parent checks the count. Parents in
   Python pass `check_modes.path(builds, "speed")`. Resolve a path only if it is not empty.
5. Put each comparison between modes under `if len(results) > 1:`, and print
   `describe(results)` where the text says "both modes": `review_joint/joint.py:507`,
   `review_skip/process.py:452`, `review_persist.py:343`, `review_persist_prod.py:290`,
   `review_targets.py:333`, `reconcile_check.py:268`. Also `run_family/check.py:810`,
   `httpgrant/model_check.py:364`, `durable_window/cli_check.py:183`,
   `fanout_window/check.py:347` and `:426`, and `terminal_input/check.py:177`. Then search the
   final `print` of every changed script for a fixed mode count or "debug and speed".
6. Plans as data: `tests/cli_verification/matrix.py` and `tests/window_verification/plan.py`
   get a `modes` parameter whose default is `check_modes.select(("none", "speed"))`. Their
   checks test both settings with explicit modes, with hand-written lists for the default.
   `tests/provider_transport/gate/evidence.py` requires exactly the selected modes, and
   `replay.py --mode both` means the selected modes.
7. `mise.toml` and `*.sh`, line by line. After `set -eu` add `. scripts/check-modes.sh`. A
   task without a script block becomes one only if it needs the helper. Then use
   `$check_modes`, `$check_flags`, `$check_tool`, `$check_plain` and the two argument
   forms. Put a single `-o:speed` build that has a debug twin,
   unchanged, in `if [ -n "$check_release" ]; then ... fi` (R1 allows the literal there). In
   `verify:event-reconcile` the loop at `mise.toml:2430` becomes
   `for build in debug ${check_release:+speed} fault` and the arm at `:2433` becomes
   `speed) flags="-o:$check_tool" ;;`. Its process check has fixed positions, so the speed path
   at `:2441` uses the empty form. Keep each `noko_artifact.py build` command on
   one line: `tests/noko_artifact/check.py:561` counts them, and the count must not change.
   Update text that other checks read (`tests/cli_verification/check.py:272` and `:418`).
8. Add `build:noko-check`, `verify:check-modes` and `test:release`. Change the `depends`
   lists and `.raven/bin/noko` uses, also in `connectorhost`, `documentcli`,
   `graphql_public_config`, `searchcli` and `searchindex`. Put `verify:check-modes` in `test`.
9. Put `real_consumers` in `tests/noko_artifact/check.py` under `check_modes.release()`,
   with the printed line for the default run.
10. Add to `AGENTS.md`:

    ```text
    Checks compile with `-o:none`. Only `ODIN_CHECK_RELEASE=1` (`mise run test:release`) adds `-o:speed`.
    Take modes from `scripts/check_modes.py` or `scripts/check-modes.sh`. `mise run verify:check-modes` enforces this.
    ```

11. Run `python -m py_compile` on each changed Python file and `sh -n` on each changed
    script and task body. Then run A1 to A7 and report each result, including failures and
    checks that did not run.

## Left open

- **Gate conflict.** The independent gate rejects a slice with "no production Odin change",
  and this slice forbids product changes. Do not add a token edit to pass it. The workflow
  owner must waive that rule for this slice.
- Raven compiles its own runners for `raven quint test` and `simulate`. Those flags belong
  to the pinned Raven, so class R tasks and these runners keep the compiler default.
- `scripts/migration/verify.py` and the verifiers under `.riela` keep both modes. They are
  acceptance gates of the migration workflow, outside `mise run test`, and `AGENTS.md` says to
  keep independent gates intact.
- Many tasks still build their own `-o:none` copy of `noko`. `noko_artifact.py` shares only
  the optimized build. Sharing the checked build is a separate change.
- Task descriptions that say "debug and speed" describe the release run. They stay, to
  avoid conflicts with parallel slices.
- A parallel slice that adds a private mode list fails `verify:check-modes` after the merge.
  That is intended. The fix is one helper call.
- Gekko gaps: none. This slice has no UI or native code. I saw no Emaki or Bukko duplication
  from this checkout. The helper itself is repeated in four repositories by the user's decision.

## Not measured

No optimized build and no task was run for this design. On one small replay package,
`-o:none` took 1.2 s and `-o:minimal` 0.8 s, one run each. So the change to commands without
a flag is for the rule, not for speed.
