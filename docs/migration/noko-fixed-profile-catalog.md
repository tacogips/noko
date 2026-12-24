# Fixed profile model identifiers

Superseded on 2026-12-24 for model names by
[model discovery](noko-model-discovery.md): production Noko spells no model
name, so the fixed values below are history. The authorization rules still hold.

First design only. Implementation waits for explicit approval from read-only
Neon design review. No build or check result is claimed.

## Policy and invariant

Keep the authorization rules in [Sonnet profiles](noko-sonnet-profile.md)
and [standalone grants](noko-standalone-profiles.md). Neon should confirm
each row against production and both contracts. Fixed choices deliberately
limit authority. Configurable models would require a separate policy change.
The defect is repeated spelling of Astra and Neon across three consumers.

| Durable ID | Adapter | Exact current model | Effort | Standalone rule |
| --- | --- | --- | --- | --- |
| `claude` | Claude Code | `claude-sonnet-5-6` | medium | Keep optional explicit model and existing effort rules |
| `codex` | Codex | `gpt-6.3-astra` | medium | Require exact model and trusted profile |
| `agy` | Antigravity | `gemini-4-neon` | unset | Require exact model |

For each fixed ID the resolved launch model and advertised model must equal
the same constant byte for byte. Standalone Codex and Antigravity compare
the supplied model to that constant. Equality alone never grants a launch.
Never fill in a missing standalone value. A fresh fixed Claude selection
uses 5.6. Keep the caller's choice of catalog default.

Reject raw models as profile IDs and any supplied model override on a fixed
grant, even the current value. Keep legacy two-model switching separate.
Keep `pi-rpc`, `cursor-acp`, `kiro-acp`, `opencode-acp` and `muse-acp`
explicit with unset effort. Preserve exact launcher and singleton model
agreement, protocol validation and Pi provider/model syntax.

## Minimal ownership change

Add the leaf package `odin/profilemodels`. It has one file, `models.odin`,
with no imports. It declares only these three string constants. Use one space
before `::` in each line.

```odin
CLAUDE_PROFILE_MODEL :: "claude-sonnet-5-6"
CODEX_PROFILE_MODEL :: "gpt-6.3-astra"
AGY_PROFILE_MODEL :: "gemini-4-neon"
```

The leaf owns spelling only. It grants nothing and holds no tuple, effort,
history or policy.

* In `odin/modelswitch/profile.odin` import the leaf as `pm`. Keep the public
  `CLAUDE_PROFILE_MODEL` and add public `CODEX_PROFILE_MODEL` and
  `AGY_PROFILE_MODEL`. All three alias the leaf. Use them in `profile_spec`,
  which stays the sole durable tuple table.
* In `odin/flowrun/standalone.odin` import the leaf. Alias
  `STANDALONE_CODEX_MODEL` and `STANDALONE_AGY_MODEL` to it. Keep the actual
  comparisons and replay mutation sites intact.
* In `odin/runhost/types.odin` use the existing `ms` import to concatenate
  the three constants into `HELP_MODEL_SET`. Preserve every other byte.

`odin/flowrun` must not import `odin/modelswitch`. `odin/recovery` imports
flowrun, and `verify:recovery` forbids modelswitch in the full compiler
closure of recovery and its consumer. That gate stays unchanged.

The leaf shares static strings with program lifetime. It adds no allocation,
conversion, runtime lookup or provider access. Keep all public names. Leave
tags, effort, formats, fingerprints, argument syntax, provider defaults,
workflow roles, other models, dependencies and gitlinks unchanged.

Two existing harnesses need a matching source location.

* `tests/launch_profiles/sources.py` builds the writer of earlier records.
  Set `MODEL_FILE` to `odin/profilemodels/models.odin`. `MODEL_LINE` keeps its
  text and must occur exactly once in that file.
* The mutant stage in `odin/planhost/check.py` copies a fixed list of
  packages that includes flowrun. Add `profilemodels` to that list.

Change no case, expectation or mutant in either harness.

## Failure and compatibility

Keep usage errors for malformed or mixed syntax before opening a run.
Keep denial for missing authority, mismatched grants and failed preflight.
Require one complete standalone offer for the new routes, a nonempty
matching agent set including untaken branches, and the same binding at
dispatch. Preserve path, consent, cancellation and ticket checks. Never
trim, substitute, fall back or retry a refused launch.

Only validated model inspection and its typed snapshot may expose the
sealed historical Claude Code tuple `claude-sonnet-5-5` with medium effort.
Show the original default, catalog, desired and dispatched values.
Keep strict decode and whole-catalog grant checks. An unused old slot
blocks set, retry and resume even when another slot is selected. Require
a new run ID and fresh authorization for 5.6. Never rewrite old evidence.
Reject corrupt inspection without partial output. Reject stale fingerprints
even with a valid commitment. Refusal before launch starts no child and
publishes no selection.

## Offline acceptance

1. Extend the existing launch profile harness with independent external
   byte goldens for `workflow model --help` and `workflow model set --help`.
   Freeze the complete pre-change output including final newlines. Require
   exit zero and empty stderr. Keep the ordered lines and discovery checks.
   Never generate expectations from production constants, aliases, rendered
   help or the binary under test. Use literal inputs and independent expected
   tuples in external clients. An alias used as setup cannot prove its value.
2. Equal duplicate literals escape behavioral checks. In that harness check
   that the leaf holds each current model exactly once, in its declaration.
   Check that the three consumer files hold none of them.
   Scope this guard to production string content. Exclude comments, historical
   values, scratch writers, tests, proofs, replay fixtures and vendor code.
3. Run real debug and `-o:speed` noko and durable driver binaries. Check
   startup for each fixed default, a mixed catalog, switch and resume.
   Compare actual child argv and wire model and effort, including exactly
   one Claude model and medium effort pair, Neon without effort, private
   directories and environment. Refuse mixed legacy syntax, raw IDs,
   overrides, ungranted selections and unused grant drift. Check exact
   status and diagnostics, absent start markers and unchanged durable bytes.
4. Retain independent manifest and fingerprint vectors. Exercise old and
   current bytes crossed with old and current fingerprints, unused old
   Claude, corrupt history and repeated CLI and typed inspection without
   providers. Restore valid fakes for refusal checks. Confirm fresh success.
5. Exercise all eight standalone routes, omitted and explicit Claude models,
   swapped or missing fixed names, mixed selectors, wrong nodes, missing
   trust, wrong protocol launcher or model and path refusal. Preserve bounded
   shutdown and join checks. Run single-thread checked Odin suites with bad
   memory fatal. Keep argv borrowed through last join and release owned
   outcomes and authorizations with their original allocator on every exit.

## Evidence and integration

Keep the existing runnable Lean proofs. In `Modelswitch.lean` retain
`launch_requires_every_slot`, `launch_refuses_earlier`, `inspect_preserves`
and current reachability. In `Select.lean` retain `select_iff`, uniqueness
and `model_mismatch_denied`. These prove decisions over abstract inputs.
Independent native checks establish literal bytes, framing and process behavior.

Keep `profile.qnt`, `profile_authority.qnt`, `model.qnt` and `Select.qnt`,
all deterministic Rust witnesses and existing Raven seeds and counts.
Replay decoded inputs through public production decisions from init through
each step. Require intended divergence for ignored model, swapped route,
relabelled history, accepted old grants and ignored unused drift. A failed
build or missing fixture fails the gate.

Compare direct imports and pinned `deps.py` reports before and after.
Require `odin/profilemodels` in modelswitch, flowrun and
`tests/standalone_profiles/replay`. Run `deps.py` on the leaf and forbid
`odin/runhost`, `odin/runstore`, `odin/runstate`, `odin/flowrun`,
`odin/modelswitch`, `odin/adapter`, `odin/cmd`, `odin/aicli`, `odin/cliargs`
and `vendor/miko`. Forbid modelswitch in flowrun and its standalone replay
client. Keep modelswitch free of flowrun, host, store, adapter, CLI and Miko.
Keep adapter free of modelswitch and CLI. Preserve flowrun's adapter edge and
transitive Miko checks without direct provider imports. Keep runhost and
CLI out of flowrun. Build both external replay clients, the operator
consumer and actual CLI. Retain the private parser rejection probe.
Keep all existing requirements, exclusions and aggregate tasks, including
the recovery boundary. Put added dependency assertions in the existing
`mise.toml` gates that the scoped command runs. No new task or proof
machinery.

Use pinned mise tools and fail closed on missing prerequisites. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use
`mktemp -d "$root/run.XXXXXXXX"` for private scratch. Set TMPDIR, TMP and
TEMP there. Isolate synthetic HOME, stores, workdirs and bounded fakes.
Use separate Raven build, trace and evidence paths under `.raven`.
Clean only owned scratch. No live providers, secrets, user data, UI,
network or external services.

Verification owns one foreground pass. Record final exit status and full
log path for each command. Incomplete logs leave the gate open.

```sh
git diff --check HEAD
mise run --jobs 1 test:launch-profiles ::: test:model-switch ::: verify:standalone-profiles ::: verify:discovery
```

The coordinator runs `mise run test` on integrated sources. That run covers
`verify:recovery` and the planhost mutant stage, which the scoped command
does not select. Preserve independent gates and other lanes. Neon reports
its verdict without edits.

Integration notes. A lane that adds a scratch tree with a fixed package list
containing flowrun or modelswitch must include `profilemodels`. A later model
change edits the leaf and the independent expected values. It needs its own
authorization review.
