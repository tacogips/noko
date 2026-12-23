# Exclusive workflow serve selection

First design for the reconciled a0aee8b1 checkout. Independent approval is pending.

## Invariant and ingress

Only the exact `workflow serve` branch of `odin/cmd/noko/main.odin` changes.
For every borrowed tail `args[3:]`, decide once before effects. Either refuse,
or pass the entire original tail in order to exactly one existing entry.
Its exact parser must accept before any operational work. No retry on failure.
Keep root discovery, top-level serve, work serve, session, GraphQL, model,
provider and all other commands in their present order.

Today rerun checks a partial vocabulary, unified configuration scans next,
then leading managed and four activity routes precede three anywhere scans.
Later leading modes precede the file fallback. This lets a permissive operand
swallow a selector, for example a catalog dependency ID or rerun step.
Replace competing selections with one pure whole-tail classification.

## Ordered contract

These are the 20 leading spellings in dispatch order. Entry stems mean
`STEM_serve_main` except where written in full. Uppercase operands are data.
`STORE` expands to `--store ROOT --once`, `REV` to `--if-revision R`,
`KEYS` to `--keys DIR --instance I --generation G (--scope S)+`, and
`FROM` to `--once --allow rerun REV --store ROOT --run-id C --from-run P --from-step S`.
Brackets denote optional groups and slashes separate alternatives.

| Leading token | Remaining arguments | Entry |
|---|---|---|
| `--configuration` | `--profiles --profile-dir ROOT --allow FIELD --once [ADMIN]` | config_unified |
| `--managed` | `catalog KEYS` or `runtime N --store ROOT KEYS` | managed |
| `--session-directory` | `STORE` | session_directory |
| `--session-activity` | `N STORE --allow health/progress` | activity |
| `--loop-views` | `DEFINITION ID@REV [ID@REV ...] STORE` | loop |
| `--manager` | `ID STORE --allow read` or `ID STORE --allow send/replay/retry REV` | manager |
| `--catalog` | `[--once] [--read] [--source] [--author] [--delete] (--allow-dependency ID)*` | catalog |
| `--configuration-profiles` | `--profile-dir ROOT --allow read/create-profile/switch-profile/remove-profile --once` | config_profiles |
| `--configuration-admin` | `NAME --root ROOT --once --allow FIELD [ADMIN]` | config_admin |
| `--configuration` | `--profile-dir ROOT --profile NAME --allow read/update-appearance --once` | config |
| `--runtime` | `N STORE [--events/--models]` | runtime |
| `--launch` | `N STORE RUN` | launch |
| `--execute-workflow` | `N --workflow-name NAME --workflow-id ID STORE RUN` | execute |
| `--generation` | `G --runtime N --store ROOT [--console PROFILE]` | generation, internally console for the suffix |
| `--session-diff` | `LEFT RIGHT STORE` | diff |
| `--control` | `ID STORE --allow` then `cancel REV`, `resume REV [GRANT]` or `continue REV --question-id Q GRANT` | control |
| `--rerun` | `FROM GRANT` | rerun |
| `--lineage` | `C STORE` | rerun |
| `--rerun-session` | `--workflow-id ID FROM [--max-steps K] GRANT` | session_rerun_main |
| `--session-views` | `N STORE --allow family/result/progress` | views |
| `--session-snapshot` | `N STORE --allow snapshot` | snapshot |

Keep the existing parsers authoritative for values, bounds and options.
Managed scopes are distinct and match the chosen family. Catalog options
may interleave, with unique switches, at least one of read/author/delete,
source requiring read and distinct dependency IDs. Preserve loop tuple order
and distinct IDs. RUN denotes the launch parser's durable run tail, conventionally
`[--max-steps K] [--deadline-ms D] [GRANT] FILE`. Keep every accepted
runhost ordering, progress and profile grant, including repeated profile groups.
Keep launch's exclusions including `--allow-model`. GRANT uses the respective
runhost operation's grammar. Typed execution and rerun retain their identity
and budget checks. Never synthesize a grant or interpret a document as argv.

ADMIN is field-specific per `config_admin_args.odin` and `config_unified_args.odin`.
Assistant and HTTP updates take nothing, directory addition takes `--directory DIR`,
storage update takes `--storage DIR`, instance update and event registration take
`--instance ID --workflow W --source-identity S` with optional trailing
`--workdir DIR` for instance only. Unified also accepts configuration, appearance
and create/switch/remove profile roots without grants. Preserve exact schema
names and [owner authority](noko-configuration-atomic-owner.md).

## Decision and observable results

1. Map exact tokens to enum values in one place. Scan every position, including
   values, grant payloads, help tails and the last argument. Keep bounded facts
   on the stack, without mutation, allocation, IO or environment lookup. No
   prefix aliases, equals syntax, separator escape or substring search.
   A second leading-mode spelling is forbidden except for required
   `--generation` at index 6 in managed catalog or 9 in managed runtime,
   and `--runtime` at index 2 in generation. Only configuration admits
   `--profiles` at index 1 and only generation admits `--console` at index 6.
   Indices start at zero. Require the complete containing grammar for each
   exception, using existing parsers. Never exempt the spelling globally.
2. Reject repeated, mixed, nonleading and unknown reserved modes, including
   unknown `--...` in permissive data slots. Distinguish actual option positions
   from values. Preserve documented non-mode options and ordinary data such as
   `runtime`, `catalog`, `./--manager` and paths containing flag text.
   Use parser validation for ordinary syntax and guard loose operands explicitly.
   Keep `config_unified_selected` within its existing configuration role.
   Keep `rerun_mode_mixed(tail)` as a projection of the same scan, true for
   misplaced, repeated or competing rerun/lineage, false without either or
   for a sole leading one. No second selector list or independent dispatch.
3. Without an explicit mode, use pure `flowapi.route_ex` to admit only
   `--help`, `[--once] FILE` and `[--once] [--check-agent] --file FILE`
   to `flowapi.process_main`. Preserve plain versus strict path limits.
   Empty, unknown and malformed tails get usage. Never probe a path to decide.
4. Refusal exits 2 with empty stdout and fixed existing usage on stderr,
   without echo. Preserve diagnostic priority only, never execute a competing
   request. Mixed rerun/lineage always gets RERUN_SERVE_USAGE, then apply
   unified selection, leading managed/directory/activity/loop/manager,
   presence of catalog, configuration-profiles, configuration-admin in that
   order, then the leading entry (including console's eight-token form),
   otherwise flowapi.USAGE_LINE. Use existing constants or safe usage paths.
   No stdin consumption, file or store access, lock, key lookup, mutation,
   agent, bind or URL on selection failure.
5. Exact `MODE --help` exits 0 except session-directory (usage 2).
   Include managed catalog/runtime subhelp, unified `--configuration --profiles --help`
   and snapshot `-h`. Preserve exact stdout bytes, empty stderr, no extra tokens.
   Activity prints its usage as help. Preserve write failures, closed pipes,
   host exit codes, signal handling and cleanup unchanged.

## Acceptance after approval

* Only edit main and mise.toml, adding one `verify:serve-selection` task
  and one test dependency. Add `odin/cmd/noko/serve_selection_test.odin`
  with first line `#+test` and `tests/serve_selection/check.py`. No owner,
  host, service, provider, network or dependency changes.
* Run actual checked debug and speed native tests and CLI builds serially
  with pinned mise, `-vet -thread-count:1`, serial test execution and
  `ODIN_TEST_FAIL_ON_BAD_MEMORY=true` in the task. Match independent
  reviewed fixtures to all enum cases and entries. Assert 20 distinct heads,
  400 ordered adjacent denials including 20 self pairs, plus all 400 ordered
  complete-tail concatenations per build. Separately exercise both modifiers
  in both orders against every head and each other, all legal nested forms,
  displaced exceptions, truncations, duplicates, unknowns and file prefixes.
  Replace each data slot with each head, especially dependency, step, typed
  identity and grant values. Check decisions, helper truth, parser acceptance
  and unchanged argv. Reconcile exact generated, executed and passed counts
  per group and build, failing on omissions, duplicates, skips or leaks.
* For both real binaries require a denial and a positive per head, plus
  unified, both managed variants, console, runtime extensions, all six file
  forms and every help spelling. Compare exact status and streams. Use valid
  tails with controlled pre-bind failure (invalid secret/frame, missing private
  key fixture for managed) to distinguish admission from usage without serving.
  Include both orders, late flags, catalog dependency and rerun step collisions,
  misplaced file operands and unknown modes. Retain the exact expectations in
  `tests/graphql_rerun/check.py`, configuration and snapshot checks,
  `rerun_server_darwin_test.odin` and `odin/flowapi/check.py`.
* Hold a silent stdin pipe open through denial and independently check a
  seekable sentinel's unchanged offset. Compare absent and seeded private
  trees, metadata and bytes before/after. In a disposable instrumented copy
  trap host entry before store reads or bind, including fallback, and prove
  traps fire on admitted controls. Silence alone cannot prove no bind or read.
  Compile a separate targeted mutant dropping a newer selector from operand
  detection and require the named collision assertion to fail after a clean
  baseline. Compilation failure, crash or timeout never counts as detection.
* Bound every subprocess, kill and reap on timeout. Follow AGENTS root lookup
  before HOME isolation, private run temp variables and cleanup. Keep generated
  copies, binaries and evidence in designated .raven runs. No real state or
  network. Record final statuses and complete log paths. Integration owns
  source guards, receipts, preflight and all 22 retained suites including
  Lean, Quint and production replay. Neon independently reviews configuration,
  authority, activity, sessions, driver listing, model selection, control flow,
  hardcoded values, readability and regression coverage. Outside-scope failures
  go to the coordinator. No verification or migration completion is claimed.
