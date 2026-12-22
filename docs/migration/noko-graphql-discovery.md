# R6 installed workflow discovery

Design approved by read-only review. Implemented in `odin/operator`, `tests/operator_consumer`
and `mise.toml`. This is a source audit of the Darwin CLI. Verification remains open.

Implementation notes. The Quint model is `odin/operator/discovery.qnt`. Its replay runner is
`odin/operator/replay` and its gate is `odin/operator/tests/quint_check.py`, wired into
`verify:discovery`. The checker `odin/operator/tests/check.py` now also runs on a debug binary.

## Installed surface

`odin/cmd/noko/main.odin` gives any-position `--catalog` priority.
Otherwise only a leading runtime, diff or control selector takes its own
serve route. File topology, catalog rights, plain runtime status at 70 and
the separate work list at 71 already have entries. Keep their exact contracts.
Catalog rights combine on one host. Work has one topic form. There is no
combined runtime mount or generic control grant. Keep pinned odin-graphql
service opt-ins separate. Add no dependency, mount, provider or availability claim.

The Darwin serve parsers and server schemas give the following missing rows.
Prefix each suffix with `noko.workflow.` and each command with `noko workflow `.
Expand `C` to `serve --control ID --store ROOT --once --allow` in every rendered command.

| Index | ID suffix | Command | Sole operation |
| --- | --- | --- | --- |
| 101 | serve.session-diff | `serve --session-diff LEFT RIGHT --store ROOT --once` | `sessionDiff` |
| 102 | serve.runtime.events | `serve --runtime N --store ROOT --once --events` | `sessionEvents` |
| 103 | serve.runtime.models | `serve --runtime N --store ROOT --once --models` | `sessionModels` |
| 104 | serve.control.cancel | `C cancel --if-revision R` | `workflowCancel` |
| 105 | serve.control.resume | `C resume --if-revision R [GRANT]` | `workflowResume` |
| 106 | serve.control.continue | `C continue --if-revision R --question-id Q GRANT` | `workflowContinue` |
| 107 | continue | `continue --store ROOT --run-id ID --question-id Q --if-revision R --answer true\|false GRANT` | Local answer and resume |

Use canonical positive decimal run IDs and an absolute private store.
Each host fixes its operands at launch. Require 64 lowercase hex characters
on stdin followed by LF and EOF and the matching request bearer.
Bind only to 127.0.0.1. Allow one attempt in 60 seconds with a hard alarm
at 61. Limit the body to 32 KiB and the document to 8 KiB with one root.
Responses fit 64 KiB except for diff at 512 KiB.

* Diff compares one ordered pair in one store. Equal IDs are valid.
  Allow no arguments or aliases. Cap entries at 512 and result and projected
  nodes at 16384 each. Never apply the runtime response cap here.
* Runtime without a suffix serves only `sessionStatus`. Exactly one suffix
  after `--once` replaces it. Events reads one committed page with `after`
  from 0 to 4096 and `limit` from 1 to 64. Defaults are 0 and 32.
  Models takes no arguments and reads sealed choices once. It reveals no
  paths or digests and probes no provider.
* Control binds one verb and revision from 1 to 4096. Match the mutation's
  `ifRevision` to that revision and the owned head. Cancel forbids grants.
  Resume permits grant-free redisplay but needs separate consent to launch.
  Continue binds the current 224 lowercase hex question ID and requires
  the same `questionId` and a boolean `answer` in the mutation. Both values
  continue. Never put `--answer` on the host. Return only a confirmed decimal
  revision on success. The bearer alone never grants launch.
* Direct continue uses `runhost/wait_parse.odin` and the resume parser.
  Show the canonical order above. After the store and ID pairs the three
  question options can vary in order and must occur once each. Cap the
  tail at 72 tokens. Use the pending question and revision from status.
  Both continue paths require the complete matching sealed resume grant
  before consuming an answer once. Explain the single grant with its
  sealed alternate where applicable and the mutually exclusive full profile
  grant. Control rejects an absent continue grant during parsing. Direct
  parsing can accept its absence before execution denies authority.

## Discovery invariant

Keep the table and pure rendering in `odin/operator`. Keep public observations
in `tests/operator_consumer`. Import no host or schema code. Each exact ID
selects one immutable entry by value. Its ordinal, scope, effects, grant,
result, limits and rendered block agree through enumeration and lookup.
Use distinct operation tags and truthful group titles for comparison,
runtime reads, control and local continuation. Append enum values only.

All six hosts read the store, listen and return Stream. The first three
use Loopback and never write, repair or launch. All controls add Writes_Store.
Only resume and continue add Launches for possible dispatch. Append
Loopback_Write and Loopback_Store_Launch grants for these two effect sets.
Check each combination exactly. Preserve the old grant rules for all prior
IDs including catalog. Local continue reads and writes the store and can
launch with Store_Launch and Report. It never listens. No new row uses Network.

Give each row a valid placeholder example, explicit authority and safe
offline help. Use `noko workflow serve SELECTOR --help` for each leading
selector and `noko workflow continue --help` locally. Events and models
share runtime help. Keep the old footer links. The renderer omits `limit`,
so expose bounds in the new visible fields as well as typed metadata.
Keep all old blocks unchanged and the full index within 65536 bytes.
That bound records the 108-entry contract. For root help alone it is superseded
by the [115-entry capacity
amendment](noko-operator-115.md#root-help-capacity-amendment-pending-neon-approval).
Borrow static strings and caller buffers. Unknown IDs, invalid indices and
short buffers return failure with no usable output. Check exact fit, one
byte short, sentinel storage and zero allocations. Never retain trace views.

Malformed serve tails exit 2 before token input or bind. Help touches no
store. Failed reads expose no partial data. Stale or mismatched control
cannot authorize a write. A lost or unconfirmed reply does not prove rollback.
Inspect status before retrying. Preserve existing diagnostics and exit codes.

## Acceptance and integration

The totals below describe this slice. Later rows at 108 to 114 bring the
table to 115, see [the integration design](noko-operator-115.md). Worker
placement rows at 115 to 118 bring it to 119, see
[the worker discovery design](noko-operator-119.md).

1. In operator tests replace segmented tail arithmetic with one independent
   literal ID sequence. Keep separate authored expectations in the consumer
   and `odin/operator/tests/check.py`. Check all 101 old positions, all seven
   additions, uniqueness, exact total 108, lookup round trips and both ends
   of the range. Pin rerun and lineage at 96 and 97, topic at 98, serve
   generation at 99 and event occurrence with its store write grant at 100,
   even in `rerun_test.odin`.
   Preserve every historic anchor, prefix, negative and unrelated help check.
   Replace old last-position assumptions with explicit positions. Never
   derive expectations from production. Compare full new public records.
2. Extend the existing checker against real debug and `-o:speed` binaries.
   Compare complete stdout, stderr and status for root help, both aliases
   where installed, and all four offline help routes against independent
   bytes. Check the runtime help body even though its usage line omits
   suffixes. Hold stdin open without data under a timeout for help and
   early rejection. Cover swapped, stacked and repeated suffixes, mixed
   selectors, missing once, extra diff grants, cancel with consent, missing
   continue question or control grant, wrong answer location, bad hex,
   revision 0 and 4097 and duplicate direct options. Exercise valid tails
   through the real parser with invalid token EOF or isolated missing store.
   Distinguish post-parse refusal from usage. Assert no endpoint or launch.
3. Extend `proofs/Operator.lean` under the existing Raven proof command.
   Prove for duplicate-free concatenation that each old key retains its
   lookup index and each suffix key resolves at prefix length plus its
   suffix index. Retain miss and uniqueness proofs. Use no admits or added
   axioms. Native lists establish the concrete correspondence.
4. Model exact lookup and indexed selection independently in Quint.
   Record init, action and inputs. Require deterministic witnesses for
   each new scope, status, lineage, unknown near-matches and invalid indices.
   Replay typed inputs through public production lookup and enumeration.
   Compare hit, ID, ordinal, grant, effects, result and bounds at every
   step including init. Reject missing witnesses and malformed traces.
   Require a passing original and observable divergence on the same traces
   for swapped mounts, shifted lineage, dropped launch, writable read and
   a 64 KiB diff mutant. A build failure never counts as mutant rejection.
5. Extend `verify:discovery` in `mise.toml` in place. It already feeds
   `test`. Retain shipped binary, catalog, checked memory, vet and public
   dependency gates in both applicable build modes. Keep operator and
   consumer independent of runhost, stores, adapters, UI and vendor code.
   Reuse existing public host checks for synthetic private stores and
   ephemeral loopback only. Discovery requires no live listener. Use no
   real credentials, user data, external services, UI or live providers.

Resolve the build root with `python3 -B scripts/odin_paths.py` before changing
HOME. Use a private `run.XXXXXXXX` there for synthetic HOME and all temp
variables. Separate Raven builds, traces and mutant outputs under `.raven`.
Clean only owned scratch. Keep minimized regression traces under tests.
Use pinned tools and fail closed on missing prerequisites or incomplete logs.

After approval and implementation the verification node runs once in the foreground.

```sh
git diff --check HEAD
mise run --jobs 1 verify:discovery ::: verify:graphql-runtime ::: verify:graphql-control ::: verify:graphql-models ::: verify:graphql-diff
```

Record final exit status and complete log path for each command.
The coordinator runs `mise run test` on integrated sources. Reconcile any
concurrent registry append explicitly before integration. Preserve gitlinks,
other lanes and all existing proof gates.
