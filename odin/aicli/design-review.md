APPROVED

# Design review: odin/aicli/design.md (`noko ai run`)

Reviewer role: design review. I wrote `design-review.md` and `proofs/Aicli.lean`,
and I corrected `design.md` in place (corrections R1–R7 below). I wrote no
production code, Quint, replay or tests. I did not delegate any of this work.

## Verification evidence

| Item | Value |
|---|---|
| Command | `mise exec -- .raven/raven lean prove odin/aicli/proofs/Aicli.lean` (from the Noko root) |
| Executed by | The Riela coordinator's `scripts/watch-proof.sh aicli`, not me. My shell refused this command (`This command requires approval`), so I read the coordinator's log after each saved proof change. I never wrote that log. |
| Log | `.raven/noko-aicli/co-proof.log` |
| Digest in the log | `6e2176d875ffa3efea3016b010f5d28791694eade29f277047006dbf90cda92f  odin/aicli/proofs/Aicli.lean` |
| Digest of the final file | I ran `sha256sum odin/aicli/proofs/Aicli.lean` myself and got `6e2176d875ffa3efea3016b010f5d28791694eade29f277047006dbf90cda92f`, the same value. I made no proof edit after that run. |
| Result | `axiom audit ok: odin/aicli/proofs/Aicli.lean (1135 declarations, 465 theorems, only propext/Classical.choice/Quot.sound)`, `exit 0` |
| Manual scan | `grep -nwE "sorry\|admit\|axiom\|native_decide\|implemented_by\|extern\|unsafe\|opaque"` matches only two comments (line 12 header, line 508 the word "opaque" in a docstring). There is no `sorry`, admit, custom axiom or `native_decide`. |

The next workflow step must re-run the proof itself before the implementer
starts. This approval covers only digest `6e2176d8…`.

## Corrections made to design.md

* **R1 Late cancel (correctness).** In the original design the flag was not
  read after `host.run` returned. A SIGINT that arrived after the adapter's
  last poll but before `disarm` was lost, and the run printed the answer with
  exit 0. Now `execute` calls `disarm` first, reads the flag once, and passes
  it to `machine_outcome(v, late)`. With `late`, a `Completed` classification
  becomes `Cancelled` (exit 130, empty stdout). Every other classification is
  kept, so a deadline stays `Timed_Out`. Reading the flag after `disarm`
  closes the window: a signal that arrived before `disarm` is in the flag, and
  one that arrives after it terminates `noko` by its default action. Changed
  §4, §6, §9 and §10. Proved: `late_cancel`, `timeout_not_cancel`,
  `settle_*`.
* **R2 Counters are incremented, not assigned.** With `launches = 1` the bound
  "at most one dispatch" held by assignment and said nothing. Now `launches +=
  1` happens exactly on `go`, and `stdin_reads += 1` on each accepted stdin
  call. The bound comes from the phase order. Proved: `at_most_one_dispatch`
  (counts `go` results over every call sequence), `step_launches`,
  `runOps_launches`, `at_most_one_stdin_read`.
* **R3 Usage decisions are guarded.** `machine_decide` copied any `d.stop` of a
  `Usage` decision. A hand-built `Usage` decision carrying `Help`, `Version` or
  `Completed` would have exited 0 with empty stdout. Now only a usage stop
  (rows 1–16 or `Internal`) is kept, and anything else becomes `Internal`.
  Proved: `usageGuard_facts`, invariant clauses 9–11 and 21,
  `exit_zero_has_output`.
* **R4** `exit_code(None) = 1` is stated, so `exit_code` is total.
* **R5 Meaning of `launches`.** It counts calls into the adapter
  (`Host.run`), not child processes. Process spawning after a dispatch is
  gated by the adapter's admission, which spawns nothing on refusal. That is
  an assumption proved in `odin/adapter`, and it is now written as one.
* **R6 §13 rewritten.** The obligations (P1–P9) now name the Lean theorems
  and list the proof assumptions.
* **R7 Model, replay and tests follow R1–R3.** The `outcome` operation takes
  `late`. New invariant `S6b_late_cancel`. New runs `late_cancel_run` and
  `late_timeout_run`. The replay decodes `late`. New package tests: late
  cancel through a scripted host, `disarm` before the late read, and forged
  usage decisions.

## Decisions I checked and accepted

* **Adapter is the single authority for model charset, path length,
  UTF-8/blank/NUL prompt, environment and limits (late checks in stdin
  mode).** I read `admission_reason` in `odin/adapter/plan.odin`. These
  refusals happen before `open`, so no process starts. `Run_Rejected` exits 2
  after a dispatch, and S10 is stated over stops, not over exit code 2.
  Duplicating these rules in aicli would create a second rule set that could
  drift from the adapter's. Accepted.
* **Fixed `PATH=/usr/bin:/bin`, only `HOME` and `PATH`.** Both names pass
  `env_name_allowed`. `HOME` must be absolute, which `--home` enforces and
  `env_valid` re-checks. No ambient variable is read. Accepted, and listed as
  a dropped capability.
* **Routing and option tables against the actual `cliargs.parse`.**
  `--remote`, `--remote=x` and `--all-remotes` resolve before the table and
  give `Remote_Unsupported` with `remote = {}`. Non-`multi` repeats are
  `Duplicate_Option`. `Help` is returned only after an error-free scan. `rest`
  is `args[i+1:]`, which is never classified. Seven non-repeatable options
  with zero positionals fit the 7-item buffer. All confirmed against the code.
* **Terminal evidence.** `classify` needs reason `None` plus all of these:
  `ALL_EVIDENCE`, stop `Completed`, `turn_completed`, no cleanup failure, not
  `unknown_outcome`, and nonempty text. It recomputes the category from the
  reason. This follows Riela's "unknown is never success" and is stricter
  than the adapter alone (it also requires nonempty text).
* **Exit table**, **one total deadline** handed down as the remainder
  (`1 ..= budget <= MAX_DEADLINE_MS`), and the **unbounded final write** (now
  ended by a signal's default action after `disarm`).

## What the Lean contract proves

Models over byte lists, naturals and enumerations, in `proofs/Aicli.lean`:

* Admission. `gate_none_iff` (all sixteen rows pass iff `RunOk`),
  `decideRun_consent` and `consent_needs_flag` (consent only from the parsed
  `--authorize-launch` with a dispatch scan), `help_decision`,
  `syntax_decision`, `gate_ignores_prompt_bytes`, `decideTop_never_runs`,
  `route_cases`, `route_run` (options only after `ai run`).
  `decideRun_usage_stop`.
* Composed with the machine over every call sequence:
  `launch_requires_valid_run` (a dispatch implies `ai run`, the flag in the
  option region, local target, absolute `--claude`/`--workdir`/`--home`, a
  valid model and deadline, and exactly one prompt source),
  `stdin_requires_flag`, `no_effect_without_run` (help, version and every
  usage stop cause no dispatch and no stdin read), `help_no_effect`,
  `no_flag_no_launch` (no prompt bytes can stand in for consent),
  `argv_stop_no_launch`.
* Single dispatch. `at_most_one_dispatch`, `at_most_one_stdin_read`,
  `dispatch_limit`.
* Settlement. `result_only_when_verified` (stdout `Result` implies one
  dispatch, reason `None`, and an accepted `outcome(v, false)` with all seven
  evidence conditions), `no_output_on_noncompletion`, `exit_zero_has_output`.
* Cancellation. `stdin_cancel`, `dispatch_cancel`, `late_cancel`,
  `timeout_not_cancel`, and `cancel_preserved` (a decided `Cancelled` survives
  every later call, keeps stdout empty, adds no dispatch, and exits 130).
* Pure procedures. `exit_zero_iff`, `exit_fits_u8`, `exit_cancel_timeout`,
  `usage_exit_nonzero`, `classify_completed_iff`, `classify_timeout`,
  `classify_cancel`, `classify_rejected`, `classify_blocked`,
  `*_never_success`, `remaining_ok`, `remaining_false_iff`, `parse_sound` and
  `parse_complete` (against an independent `digitsValue`), `parse_le_max`,
  and evaluated boundaries `parse_one` … `parse_empty`.
* Refusals and invariant. `refused_frame`, `refuse_frame`, and
  `reachable_inv` (22 clauses over every reachable state).

No theorem assumes its conclusion. Each one constrains a concrete
definition (`gate`, `route`, `decideStep`, `step`, `classify`, `settle`,
`parseDeadline`, `remaining`, `exitCode`).

## Proof assumptions and remaining risks

* `cliargs.parse` yields the `RunParsed`/`TopParsed` facts described in §3.2,
  and `rest` is never scanned. That is its own contract
  (`odin/cliargs/proofs/Cliargs.lean`), not re-proved here.
* The adapter spawns no process on admission refusal and classifies outcomes
  as in `odin/adapter`. The `Reason`→`Category` table is copied from
  `types.odin`, so the package tests must cover the copy.
* The shell calls the machine as in §6 and calls `authorize`/`Host.run` only
  in the `go` branch. Faithfulness of the Odin code to these models rests on
  the replay (§12) and the package tests (§14).
* Unverified: availability of `sigaction` (without `SA_RESTART`), `isatty`,
  `poll`, `read` and `write` in the pinned `core:sys/posix`. The implementer
  must confirm them. Also unverified: compatibility of Miko's fixed argument
  vector with a real Claude Code release. Signals, memory safety and real
  process behaviour are outside the proof.
* Process note: the design step reported that it ran as Fable 5.2, while the
  owner's memory note says Fable models are not to be used. I am Opus 5.5. The
  owner should confirm whether the design input is acceptable. My review
  re-derived every claim I relied on from the sources.
