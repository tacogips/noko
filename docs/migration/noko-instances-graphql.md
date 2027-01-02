# Local workflow instances

First design. Implementation waits for explicit approval from read-only design review.
No check has run. This lane owns named instances only.

At Rust revision `a5e62e1`, the instance store isolated profiles and scopes,
sorted identities and rejected duplicate creates and missing edits.
The CLI and GraphQL views filtered by workflow, returned environment names
without values and removed the environment file path. The definition held
identity, workflowId, optional sourceIdentity and displayName, and configuration.
The old configuration decoder rejected unknown fields. Keep the named flow.
Exclude merged scope lookup, automatic profile selection, path references,
ephemeral instances, rebinding and configuration patches.

## One service

Add `odin/instances`. Both adapters call its synchronous typed operation.
It owns validation, definition admission, Hako SQLite snapshots, commit and
safe results. Keep SQL, handles and publication private. Put the pure
transition in `odin/instances/decision` so replay needs no SQLite or host.
The service derives facts from the locked snapshot and applies only the
returned change. No caller supplies current state or an admitted digest.

Add a thin Darwin branch in `odin/cmd/noko` beside workflow dispatch.
Own argument decoding, command help, GraphQL schema and transport there.
No CLI subprocess bridge or SQL in resolvers. Reserve future global help
placement immediately after workflow catalog. Leave `odin/operator` ordinals
and shared tests unchanged. No provider, execution, sandbox, grant, catalog,
config, dependency or other command changes.

Borrow arguments through return. Copy plan summary fields before
`flowplan.release` and SQL columns before stepping or finalizing.
Return bounded owned results with a caller allocator and one release.
Copy into the GraphQL response arena before release. Defer rollback,
statement, image, descriptor and lock cleanup on all exits. Allocation
failure returns no partial owner. Retain no session or trace borrows.

## Wire contract

Use `noko instance VERB --store ROOT --profile P --scope user|project`
with the following operands. ROOT is an explicit absolute private directory
for one operator and project context. Never infer it from HOME or cwd.
Each server fixes the same triple at launch. Scope is also the workflow
scope. No fallback between scopes, profiles, stores or transports.

| Verb | Extra operands | GraphQL field and arguments |
| --- | --- | --- |
| create | `--identity I --workflow W --definition FILE --display-name N --if-revision R` | `createWorkflowInstance(identity, workflow, displayName, ifRevision)` |
| show | `--identity I` | `workflowInstance(identity)` |
| list | `[--workflow W] [--after I] [--limit L]` | `workflowInstances(workflow, after, limit)` |
| update | `--identity I --display-name N --if-revision R` | `updateWorkflowInstance(identity, displayName, ifRevision)` |
| remove | `--identity I --if-revision R` | `deleteWorkflowInstance(identity, ifRevision)` |
| serve | `--once --allow read|write [--definition FILE]` | One request |

Show and list are queries. The other three fields are mutations.
Use required String arguments except optional list filters and Int limit.
Reject explicit null, duplicate, extra, missing or mistyped inputs.
Read mode permits only queries. Write mode permits only mutations.
Require FILE for create only. For serve permit FILE only with write and
mount create only when supplied. No request chooses a file or authority.
Provide offline `instance --help` and per-verb `--help` with actual syntax,
revision rules, server consent and examples. Reject bad launches before
stdin, bind or store access. CLI exits 2 for usage, 1 for operational
failure and 0 for successful JSON output or help.

Profile, identity and workflow use 1 to 128 ASCII letters, digits, dots,
underscores or hyphens except dot and double dot. Compare bytewise.
Use public display labels of 1 to 128 ASCII letters, digits, internal
spaces, dots, underscores or hyphens. Reject blank or padded labels.
Reject bearer-shaped 64 hex strings in public inputs. These are public
names only. No arbitrary text payload or secret input channel.

Create, show and update return identity, profile, scope, workflowId,
workflowScope, displayName, workflowRevision, planInstance and revision.
The two plan digests are lowercase hex. Revision is a canonical decimal
string without sign or leading zeros. Omit sourceIdentity and configuration.
Remove returns identity, removed true and the tombstone revision.
List returns instances and hasMore. Restrict to live rows in the exact
partition, then match workflowId exactly if supplied. Order by identity
ascending after the exclusive cursor. Default and maximum limit are 32.
Reject limits below one or above 32. Fetch one extra to determine hasMore.
Each page sees one committed snapshot.

Reject configuration even when empty. Deny environment names and values,
resolution commands, paths, defaults, node patches, grants, source overrides,
caller digests and unknown nested fields. Never persist or echo raw requests,
source, credentials, roots, bearer or grant settings in rows, output,
diagnostics or logs. Use fixed error codes without input interpolation.

## Admission and commit

For create read one owner-private absolute FILE selected by the operator.
Cap at 1 MiB and honor tighter compiler bounds. Use `flowplan.compile`
with no bindings, `admit` with Compute only, no dependencies and no agent,
then `summary`. Require exact summary ID equality to W. Copy summary
revision and instance from this same plan. Reject missing, malformed,
unbound, mismatched or denied definitions. Never retain the path.
Later reads and renames preserve the original pair even if FILE changes.
Future dispatch must independently re-admit and match both digests.

Key every row by (profile, scope, identity) inside ROOT. Include tombstones
in uniqueness and capacity. A never-used key has revision zero. Use checked
positive signed 64-bit SQLite revisions. Under exclusive writer lock reload
the latest image and decide in this order after input and authority checks.

| Condition | Outcome |
| --- | --- |
| Create on live key | AlreadyExists |
| Show, update or remove on absent or deleted key | NotFound |
| Mutation with unequal expected revision | Stale |
| Revision at maximum or new key beyond 4096 keys | Limit |
| Create on unused or deleted key with admitted plan | Install a live binding |
| Update on live key | Replace only displayName |
| Remove on live key | Keep only key, deleted flag and next revision |

Each accepted write advances exactly once, including same-name updates.
Guard the SQL change by key, prior status and exact revision. Require one
affected row. Use unique insert for first create. Never reset or recycle
revisions. Recreate requires the delete revision. For lost replies return
the current tombstone revision as typed NotFound metadata on authorized
show only. Never list deleted rows. Duplicate and stale retries cannot
write again. Denials leave all keys and the published image unchanged.

Follow workboard/store publication and the pinned Hako archive convention.
Use component-wise no-follow opens, pinned directory descriptors, owner and
ACL checks, private 0700 directories and regular single-link 0600 files.
Reject traversal, substitutions and unsafe lock or stage entries.
Use a fixed instance image and writer lock. Never derive paths from IDs.
Missing image in a valid root means empty. Reads never create or repair.
Validate the bounded 64 MiB SQLite image, schema version, integrity,
types, keys and row invariants before use. Reject malformed rows as a
whole. Use bound statements and a private transactional candidate.
Validate, sync and atomically rename a fresh same-directory stage under
lock, then sync the directory. Never open an untrusted live database
with writable sidecars. Ignore abandoned stages as data. Clean only owned
scratch. Return Busy, Unsafe, Corrupt, Unsupported, Resource or IO as
appropriate. Pre-rename failure preserves old state. Uncertain publication
returns Indeterminate. After disconnect or output failure reopen and show
before retry. Never infer rollback or repeat dispatch.

## Single request

Reuse `oneshot_darwin.odin`, runtimesession and pinned odin-graphql
`serve_one_with_executor`. Require non-tty stdin with 64 lowercase hex
bytes, LF and EOF. Announce only the ephemeral IPv4 loopback GraphQL URL.
Require exactly one matching Host and one matching Authorization bearer.
Keep 401, the 60 second deadline, hard alarm at 61 and existing host exits.
Consume even a denied or disconnected attempt. Settle once, end the
borrow, release listener before service and wipe the token.

Keep flowapi budgets including 32 KiB body, 8 KiB document and 64 KiB
encoded response. Limit to one root. Validate the entire operation,
variables, fragments, aliases, selections and bounded mutation response
before writing. Require exact principal, mode, kind and field through
`rs_check` and one `rs_dispatch`. No definition or store access on failed
admission. Preserve transport errors. Map domain failures to stable typed
GraphQL errors with no success data and matching CLI reasons.

## Acceptance after approval

* In both debug and `-o:speed` run independent real CLI processes and
  fresh one-shot binaries over loopback. Reopen after every operation.
  Run all five operations entirely on each surface. Also create by CLI,
  show, filter and rename over GraphQL, then show and remove by CLI.
  Reverse the surfaces. Check deletion by show and list on both.
  Use a real literal plan and compare both digests with public flowplan.
  Change the source after create and check binding stability.
* Repeat the same ID across user, project, profiles and roots. Check
  independent versions, filters, page boundaries, byte order and capacity.
  Exercise duplicate create, unknown IDs, bad decimal forms, overflow,
  stale remove, repeated delete and recreate. Expect revisions 1, 2, 3,
  4 across create, rename, delete and recreate. Reject writes using 0,
  1, 2 or 3 against the new live row. Race two processes at one revision
  for one winner. Race a stale update against a fresh one for only the
  fresh change. Compare reopened rows and unchanged denial snapshots.
* Exercise missing inputs, bad plans, wrong IDs, denied roles, dependencies,
  agents and grant flags. Test malformed SQLite, links, permissions, busy
  locks, interrupted staging, failure around rename and lost replies.
  Require complete old or new images and safe retry. Inject allocation
  and output failures. Track leaks, double release and borrowed lifetimes.
* Probe wrong and repeated Host or bearer, bad stdin, mode violations,
  second attempts, malformed variables, aliases, multiple roots and
  over-budget requests. Count actual service entries and publications.
  Check zero on admission failure. Scan replies, diagnostics, images and
  stages for synthetic forbidden markers. Check command help offline.
* Prove in package-local Lean that accepted transitions strictly advance
  the selected key without overflow and preserve every other key.
  Prove denial is identity and an earlier revision cannot succeed after
  delete and recreate. Run Lean with no holes or new axioms. Exercise
  zero and maximum bounds and require a reset counterexample. This
  proves the abstract rule only. Test publication and transport natively.
* Model two partitions, live, unused and deleted keys independently in
  Quint. Record init and every action with all inputs. Require deterministic
  witnesses for each outcome, isolation, denial, racing orders and reuse.
  Replay pinned ITF through the imported production decision using only
  inputs. Compare initial and every resulting key, binding, name, revision,
  reason and effect. Require specific mismatches for ignored scope, stale
  acceptance, tombstone reset and denied mutation mutants. Keep seeds
  and shrink genuine divergences into package regression tests.
* Check public consumers and expected private symbol compile failures.
  Use the package dependency helper to require host to service to decision
  and flowplan. Forbid cmd, GraphQL and provider imports in the domain.
  Keep decision free of storage and IO. Preserve existing gates.

Add `verify:workflow-instances` to `mise.toml` and `tasks.test.depends`.
Follow `verify:graphql-work` for Raven, packages, Hako and binary prerequisites.
Fail closed on missing pinned tools, witnesses, artifacts or incomplete logs.
Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private synthetic HOME, cwd,
stores and TMPDIR, TMP and TEMP. Clean only this run on exit. Separate
build, trace and evidence directories under `.raven`. Use no personal
inputs, ambient credentials, UI, external services or live providers.

Verification owns `git diff --check HEAD` and
`mise run --jobs 1 verify:workflow-instances`. Record final exit status
and complete log path for each. The coordinator runs `mise run test`
after integration. Keep review and acceptance open until their own gates.
