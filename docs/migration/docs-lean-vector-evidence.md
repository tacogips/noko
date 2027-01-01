# Evidence for the Google Docs upload vectors

## Decision and acceptance invariant

Keep the shell gate intact. Change the Lean child of
`tests/google_docs/write_check.py:proofs` to invoke the individual
`scripts/migration/formal.py` evaluator in the **same private working
directory**. Admit one more literal producer. A passing evaluation means
Lean ran successfully or an eligible identical successful transcript was
replayed. Only the current Docs consumer can say `360 vectors agree`.
It must still run the current native program and compare every byte.

This is a proposed implementation. No verification result is claimed.
The existing upload step, proofs and vector domain in
[noko-gdocs-write.md](noko-gdocs-write.md) remain authoritative. There is
no new transition, recovery protocol or exact algorithm. Ordinary dispatcher
and consumer regressions suffice for the new wiring. A future change to the
transition requires its own reviewed model and invariant before implementation.
A new exact calculation needs its own theorem. Neither is part of this slice.

## What the shell already guarantees

* In `mise.toml`, `verify:gdocs-write` runs the package check, scans
  `odin/connectors/googledocs/proofs/Upload.lean` for
  `sorry|admit|native_decide|unsafe|partial|^axiom`, then runs
  `python -B scripts/migration/formal.py .raven/raven lean prove "$proof"`.
  That is the declaration audit. Keep it once, before
  `odin build "$suite/vectors" -vet -o:none -out:"$d/vectors"` and
  `python -B "$suite/write_check.py" proofs "$d/vectors" "$d/proofs"`.
  Here d is RAVEN_RUN_DIR. Evaluation executes main and has a separate key,
  status and output. Neither operation discharges the other.
* `tests/test_completion/check.py` checks the precise Docs wrapper,
  environment, scan, order and refusal of omitted, duplicate, moved, raw
  or altered calls. Its shell double stops at the Python proofs boundary.
  Keep that exact sequence and the existing refusal tests. Do not move
  evaluation into the shell or accept another top-level formal call.
  Keep check.self_test(), all selected modes, googledocs 28 and registry 2
  completion and selection checks, fatal memory checks, driver, shipped CLI,
  offline write cases and write_mutants. The vector build stays outside
  the mode loop. Only release adds speed via the existing mode selectors.
* Gmail's `verify:gmail-write` proves its own Upload.lean, scans it and
  checks nine theorem names. Its exact `--stdout lean --run` uses the
  relative gmailwrite path from the checkout root, redirects stdout to
  lean.txt and compares with cmp and 352 native lines per selected mode.
  Keep its proof_routes, shell stream checks and counts. Matching just
  Upload.lean would confuse two different programs. Prompt receipt and
  turns retain their two ordered source/template pairs, absolute Lean,
  generated Vectors.lean byte check, merged log, filtering and 280/3466
  comparisons. Docs uses neither generated input nor a shell redirect.

## Narrow interface

Use the following Python types for the changed boundary. Keep the existing
positional entry points and successful return conventions.

```python
# tests/google_docs/write_check.py
def proofs(vectors: str, directory: str) -> None: ...
def _upload_model(directory: Path) -> bytes: ...

# scripts/migration/formal.py
def eval_command(cmd: list[str], extra: list[Path]) -> tuple[Path, str | None, bool]: ...
def main(argv: list[str] | None = None) -> int: ...
```

In proofs retain the resolved fresh 0700 directory (creation must fail on
reuse), and the source text checks for done_is_whole, again_in_order,
again_counts, parts_bounded and no_gap before either child. Let S be the
literal absolute string `str(ROOT / "odin/connectors/googledocs/proofs/Upload.lean")`
where ROOT is derived from the checked-in module. The private helper owns
one foreground child with this argv, no shell and inherited gate environment.

```python
[sys.executable, "-B", str(ROOT / "scripts/migration/formal.py"),
 "--stdout", "--seconds", str(PROCESS_LIMIT),
 "--reason", "Preserve Google Docs write_check proofs PROCESS_LIMIT for upload vector evaluation",
 "lean", "--run", S]
```

Use cwd=directory for the wrapper itself. It already fingerprints the
resolved current directory and passes Path.cwd() to execute. Keep absolute
source spelling and the original environment for PATH and import resolution.
Do not chdir the parent, copy the proof, use ROOT as cwd, substitute a
logical scratch token or add a general cwd flag. A fresh run directory
normally gives a different key. Never promise reuse across these directories.
For the task, require cwd equal to the resolved RAVEN_RUN_DIR/proofs when
that root is set. Preserve standalone proofs with its caller-created private
directory when unset. Reject checkout-root execution of this new form.
Use absolute configured tool, scratch and evidence roots in gate fixtures.

In eval_command add only equality with `["lean", "--run", S]` and empty
extra, returning `(Path(S), shutil.which("lean"), False)`. Compare literal
argv before any resolution. Require the reviewed regular source within the
checkout, refusing symlink redirection. Keep the existing three branches
and rejection default. In main require separate streams and the stated
limit and reason for this form before execution. Keep --reuse-only and
--always-run semantics and incompatibilities. Do not add these switches
to the consumer. Record the original command, exact equality contract and
empty product tuple under verify:gdocs-write in formal_gates.DIRECT.
This inventory grants no dispatch authority. Leave groups, exclusions,
formal_origin's checkout-root restriction and all replay routes intact.

PROCESS_LIMIT is 1800 seconds in google_docs/check.py. This preserves
the existing evaluator allowance, with a recorded reason for exceeding
the wrapper default of 180. It changes no search limit. Keep the caller's
1800-second wall bound too, including wrapper startup, contention and
reporting. Use Popen with binary PIPEs and communicate(timeout=PROCESS_LIMIT).
On timeout or caller interruption terminate the wrapper via SIGTERM, drain
and reap it, then propagate failure. Allow its installed handler to unwind
formal.run and stop and reap Lean's separate process group. A bare
subprocess.run timeout that kills the wrapper immediately can orphan Lean.
Retain formal's DEVNULL stdin (main only prints), cleanup and timeout 124.
No detached work, retry on timeout or fallback to direct Lean. An interrupted
or incomplete attempt cannot establish success.

On a normal return use check_returncode semantics with both captured
streams. Return only successful stdout bytes. Keep stderr captured separately
as before, including warnings and any wrapper diagnostics. Never merge,
decode, strip, filter, append markers or print a transcript into the table.
Keep the original resolved native argv, cwd, capture_output, check=True
and independent PROCESS_LIMIT. The caller owns both byte strings through
comparison. The run owner cleans scratch. Formal owns immutable evidence.

For total 10 retain the ordered product of (0,5), (0,10), (4,5), (4,10),
(9,10) with stalls 0/2/3, parts 0/254/255 and answers complete/0/3/4/5/9/10/11.
The native producer in tests/google_docs/vectors/main.odin calls
googledocs.upload_next. Check both splitlines lengths independently against
360, compare each indexed row 0 through 359 in order, then compare the full
byte strings including line endings. Print exactly `360 vectors agree\n`
only after success. Never cache that conclusion or skip the native child.

## Evidence and pin review

Reuse the existing main → fingerprint → execute → report path, with
generated=False, stream separate, no trace products, no search history
and no solver verdict parser. Preserve budget, locking, re-fingerprinting
after waiting and execution, and the immutable attempt and index protocol.
Keep the exact argv, seconds, cwd, selected environment and Lean settings,
source and proof tree membership, import roots and compiled modules,
toolchain and manifest when present, installed Lean library, tool identities,
actual executable bytes, Raven binary and selected revision, and driver
digests. For Docs ensure the PATH Lean actually launched is the tool whose
distribution is covered. Fail closed on conflicting RAVEN_TOOL_LEAN or
missing tools, and check this binding again in the fingerprint closure.
Keep pinned installation and gitlink checks independent. No substitution
of a different Lean, unreviewed Raven, source alias or generated template.

Keep mandatory_fresh for ODIN_CHECK_RELEASE=1, RAVEN_VERIFY_FRESH=1 and
CI/GITHUB_ACTIONS true or 1. Preserve invalid-mode rejection even on hits.
Only an eligible matched pass with intact manifest and both private stream
records may replay. Keep output.log, stderr.log, lengths, digests, exit,
processExit, cleanup and result.json. report rechecks bytes on delivery.
A normal direct hit calls report(row, True) silently. Preserve existing
`reused verified input` and `rechecked Raven transcript:` diagnostics on
their respective compatibility paths, and existing group reuse markers.
Do not invent a stdout banner or infer execution from silence. Record hit
versus execution from the verified origin and attempt evidence.

Changing formal.py changes every driver key. Review the following exact
dependencies together before integration.

1. Bind formal_transcripts.CURRENT_DRIVER to the reviewed new formal.py
   bytes only after checking unchanged legacy behavior. Keep OLD_DRIVER
   fixed. Explicitly exclude the new Docs argv from prior_inputs, since
   neither historic driver admitted it. Preserve the old combined-verdict
   tests, previous-pass checks and search history. Do not translate the
   displaced driver's cache wholesale, relabel old attempts or add a
   wildcard bridge. A new key may require new evidence.
2. Update formal_origin.PINS for formal.py and formal_transcripts.py from
   final bytes. Keep exact driver equality and existing read-only receipt
   validation. The root-only adapter cannot attest this private cwd.
3. Account for tests/browser_account/launch.json length and SHA-256 pins
   for formal.py, formal_transcripts.py and formal_gates.py, then the
   manifest digest in tests/browser_account/gate.py. Require independent
   review of the byte and import differences and the existing launch
   checks. Only exact pin maintenance belongs here. If unavailable, leave
   integration open. Never disable the checks or auto-bless current bytes.

No edits to scheduling, validation policy, shell selection, vendor,
bootstrap, production Odin, theorem sources or model files are needed.

## Regression and acceptance plan

Add a focused `scripts/migration/test_formal_docs.py` under existing
test_formal*.py discovery. Use private synthetic trees and tools, isolated
evidence and controlled child counters. Exercise the real proofs function
and dispatcher, including the executable boundary. Keep fixtures out of
real stores. Test the following independently.

* Freeze argv, cwd, mode, reason, seconds, stream separation and order.
  Refuse wrong directory, relative Docs, alternate absolute spelling,
  symlink, lookalike Upload, extra argument/input, alternate executable,
  missing --stdout and wrong bound. Keep Gmail and both prompt forms
  accepted exactly as before. Missing theorem or existing directory
  stops before evaluation. Failed evaluation stops before native execution.
* With the same private cwd call the dispatcher twice, observing one
  execution, the same intact origin, both streams byte-identical and the
  reuse flag. Exercise reuse-only miss, forced execution, each fresh mode,
  invalid settings, changed cwd, source, import, library, executable,
  revision and driver, input drift during execution, missing or damaged
  manifest or either stream and a forged legacy Docs entry. Require a miss
  or refusal as appropriate. Test unchanged legacy diagnostics and pins.
* Use controlled 360-row bytes and unrelated stderr. Check exact consumer
  stdout and stderr. Reject 359/361 rows on either side, swapped rows,
  a changed last row, CRLF or missing final newline, native nonzero and
  evaluator nonzero even with plausible output. Demonstrate a warm model
  cannot hide a changed native answer. Exercise timeout and interruption
  with controlled short test doubles, observing cleanup and no acceptance.
* Coordinator runs focused regressions, all test_formal*.py including
  origin and compatibility controls, tests/test_completion/check.py,
  applicable browser launch pin checks, verify:native-raven-paths,
  verify:check-modes and real verify:gdocs-write. Check Gmail and prompt
  consumers and other affected shared-driver gates. Compare the original
  and routed model bytes in equivalent private cwd and environment using
  retained baseline evidence, with the current native comparison separate.
  Keep release/fresh checks and full mise run test for final integration.
  Record checked commit, versions, pin, mode, command, key, original or
  reused attempt, final exit and complete log paths for proof, evaluation
  and consumer. Missing baseline, partial log, timeout or unavailable gate
  stays open. Synthetic tests establish routing only.

## Independent follow-ups in priority order

These are source observations about individual evidence coverage. Several
callers already retain local logs. Each needs a separate contract review.

1. **Simple tables.** tests/connector_base/check.py runs Hop.lean directly
   (652 rows). tests/web_fetch/check.py runs Address.lean (97 rows plus
   independent IANA decisions). Both inherit cwd and save both tables.
   Review each separately. web_fetch/collection_verify.py runs Collect.lean
   proof and evaluation with merged logs, 65 lines and four newline-case
   separators. Preserve that distinct stream contract.
2. **Shell and script proofs.** tests/cli_verification/{durable_plan,
   durable_routes,launch_profiles,model_switch}.sh still use direct Raven
   Lean proves with RAVEN_LEAN_SRC set to PWD for DurablePlan, Grants,
   Modelswitch and ProfileHistory. Preserve repeated callers. Their wrapped
   Quint checks and named tests already have routes. Keep Raven runner
   replay live. Durable plan's check_axioms.py and check_replay.py have
   separate pinned tool probes and scratch requirements. scripts/watch-proof.sh
   still directly proves with attempt logs. scripts/verify-design.sh
   conditionally prepends formal.py for captured proofs. Review the missing
   wrapper fixture path separately. migration/features.py and verify.py
   prepend the wrapper at execution despite raw command lists.
3. **Trace producers.** Connector base refresh runs six Rust witnesses,
   safe 2000 × 30 seed 12345 and 20 one-sample MBT seeds 1–20 with real
   replay. Web collection has direct check, Rust witnesses and seeded
   runs alongside separate bounded evidence. Preserve trace ownership,
   refusal controls and current replay. scripts/check-noko.sh and the
   migration/simulation/quint shim already route run/test. Keep the shim's
   other passthrough separate. scripts/local_quint.py has legacy fixture
   commands and native case, artifact and authorized fallback evidence.
   Inspect the actual execution route before classifying a command builder
   as unrecorded. Never admit generic raw verify or cache a replay.
4. **Generated and multi-command consumers.** tests/notion_write/cases.py
   uses Publish.lean for 192 rows and a distinct checkpoint argument,
   generated axiom and application probes and refusal controls.
   checkpoint_model.py has direct Raven check and TypeScript witnesses
   and 100 traces of 40 steps, regression, mutants and restoration.
   Preserve the backend and review separately from Rust-only dispatch.
   odin/agentpolicy/tests/{assessment,clock,clock_sequence,event_bounds,
   stream_bounds} compile Agentpolicy.olean with -R/-o and evaluate
   Assessment, Clock, ClockSequence, EventBounds and StreamBounds using
   the staged import. Bind compilation products and LEAN_PATH first.
   odin/agentpolicy/check.py also runs direct Quint check, 28 directed
   Rust runs and safe 1000 60 12345 Raven replay with leak and violation
   checks. Keep its design proof, settlement controls and current runner.

None of these sites receives a new permission through the Docs route.
