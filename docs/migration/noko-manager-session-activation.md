# Manager, session and activation dispatch

First design on `8560d038`. Implementation awaits independent Neon approval.
The [manager](noko-manager-messages.md), [directory](noko-session-directory.md)
and [activation](noko-workflow-activation.md) contracts remain authoritative.

## Ownership invariant

Only exact `workflow serve` examines the borrowed serve tail for modes.
One valid form enters exactly one existing host with the original arguments.
Reject duplicates, misplaced modes and mixtures in either order, including
selectors consumed as values, with exit 2, empty stdout and the existing
usage diagnostic before stdin, file or store access, bind or mutation.
Help retains each owner's exact grammar and has no service effects.

In `odin/cmd/noko/main.odin`, retain the following dispatch order for
diagnostics. A scan can select a usage response but cannot authorize a host.

| Selection | Owner and constraint |
| --- | --- |
| Mixed or nonleading `--rerun` or `--lineage` | Keep `rerun_mode_mixed` and the empty-tail rerun usage path |
| Leading `--managed` | Managed catalog and runtime use bare subcommands and require their own `--generation G` option |
| Any `--session-directory`, then any `--catalog` | Each requires its own leading selector. Directory accepts only `--store ROOT --once`. Catalog owns independent `--activate` and `--deactivate` grants |
| Leading `--runtime` or `--launch` | Runtime reads one run, optionally events or models. Launch admits one file through the durable run parser |
| Leading `--execute-workflow`, `--generation`, `--session-diff` or `--control` | Keep distinct hosts. Generation requires nested `--runtime N` |
| Leading `--rerun`, `--lineage`, `--rerun-session` or `--session-views` | Preserve derive, lineage read, typed rerun and view grants |
| Leading `--manager` | One run and one grant. Read omits revision. Send, replay and retry require it |
| No mode | Keep `flowapi.process_main` help, plain file and strict `--file` forms with their existing options |

The assembled rerun guard omits manager and directory. Catalog currently
checks dependency values for length and uniqueness, so even
`--catalog --read --allow-dependency --manager` can reach setup.
Use one private exact-token predicate in the entry package for competing
modes, including both additions. Reuse existing usage paths and strict
parsers. Let managed and generation validate their required nested flags
in place. Guard permissive slots such as dependency IDs and grant operands
without matching prefixes or substrings. Align manager's slash-only root
check with `runhost.root_spelling_ok`. Keep canonical ID and revision checks.
Use named bounds and explain exceptions beside the guard. Add no parser,
service, allocation or import across private boundaries.

Leave `workflow manager`, `session list/latest`, `workflow catalog`,
`workflow activate/deactivate`, durable and standalone runs, all other
commands and fallbacks untouched. Selector text in a message, reason,
document or path remains data. Preserve authentication, grant isolation,
request limits, cleanup, ordered ledger retries, read-only session snapshots
and active-head admission with existing pins. No owner or proof changes.

## Acceptance

Extend `tests/manager_control/check.py` in place before its failure summary.
Keep every existing line, test, approval and assertion. Exercise both
`DEBUG` and `SPEED` directly with separate private roots under `RUN`,
isolated catalog settings and offline fixtures. Use independent expectations.

* Check exact help streams and exits where supported. Directory help is
  usage. Exercise real manager send and read with literal `--manager` as
  message, list and latest, and catalog deactivate and activate. Compare
  returned identities, one publication, session ordering and only the
  intended active bit change across reopen.
* Retain authenticated one-shot production exchanges for manager, directory,
  catalog, launch and runtime in their gates. Check valid routing in both
  builds, including managed subcommands, generation runtime, legacy files
  and paths containing selector text. For stdin bearer hosts use malformed
  synthetic input to check the exact setup failure before announcement.
  Managed uses keys instead. Supply an absent private key directory.
  Keep successful service assertions separate from setup failures.
* Generate ordered pairs and repeats from the table against otherwise
  valid tails. Include leading, inserted and trailing conflicts, help
  mixtures, dependency and grant values, missing operands, malformed roots,
  zero, leading zeros and overflow. Exercise both legal nested forms and
  reject extra or misplaced copies. Preserve directory usage even for
  `--catalog --session-directory`.
* For each rejection compare exact exit and both streams. Check a seekable
  synthetic input stays at offset zero and use bounded open-pipe probes
  for blocking reads. Reap every child even on timeout and fail timeouts.
  Compare parent trees including absent roots, seeded files, modes, hashes,
  SQLite sidecars and ledger rows. Require no announcement. Trace the
  rejection path through source to confirm it precedes bind.

Verification owns the unchanged inventory gate, 18 independent checks and
seven tasks covering manager control, session directory, workflow activation,
GraphQL launch, GraphQL runtime, catalog admission and catalog tests.
Retain Lean proofs of owner rules, Quint models, production replay,
independent failure controls, memory checks and both builds. CLI ownership
requires native evidence beyond those proofs. Record final exits and complete
log paths. Neon reviews the whole candidate for omissions, correctness,
unexplained constants and readability. Verification and review remain open.
