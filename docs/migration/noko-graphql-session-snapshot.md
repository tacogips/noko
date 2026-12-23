# One authorized workflowSession read

First design. Independent read-only design review must explicitly approve
this contract before implementation. Acceptance remains open.

## Historical boundary

At `a5e62e1aa6e2420f1a24de437dcba95ebf516340`, the surface catalog binds
`GraphQl.session.status` to singular `workflowSession`. The three
`Cli.graphql.*` rows below select one action in `services/graphql.rs` and
`services/graphql/session.rs`. The CLI submits a variable and prints the
selected value. GraphQL `session_views.rs` checks identity and read scope.
Both CLI and `composition/graphql_views/sessions.rs` validate the ID and
serialize the loaded camelCase `SessionSnapshot` as JSON. Their scoped
loaders hide foreign records as missing. Do not port the trusted all-owner
bypass, list scan or unrestricted serialization.

`cli_graphql.rs` checks a saved run, quoted text ID, one JSONL line and
exit 1 with `SESSION_NOT_FOUND` on missing data. The served views test
checks two owners and hides both records from unrelated keys. These are
historical expectations. They do not establish Odin coverage.

## Entry points

~~~text
noko (graphql|gql) (session|inspect-session|workflow-session) N --store ROOT [--output FORMAT]
noko workflow serve --session-snapshot N --store ROOT --once --allow snapshot
~~~

Use one exact prefix and action matcher returning one typed snapshot
selector or no match. Leave every other action to the next matcher.
Claim malformed tails only after a match. Add only the leading serve mode
inside existing workflow serve dispatch. Preserve catalog precedence.
Support standalone action `-h` or `--help` and mode `--help` offline with
exit 0. Keep the serve order literal.

Rust took one positional ID and separate `--output json|jsonl|text` in
either order. Keep that order freedom for CLI operands including the now
required single `--store ROOT`. Use `runhost.root_spelling_ok` and private
root checks. No implicit store. Rust allowed 1 to 128 ASCII bytes starting
alphanumeric with letters, digits, dot, underscore and hyphen and no
double dot. Require canonical decimal `runhost.canonical_run_id` everywhere
from 1 through 18446744073709551615. No leading zero, sign, space,
normalization or overflow. Reject missing values, repeats, extras,
`--session-store`, `--include-children`, query sources and unknown flags.
Usage errors exit 2 with empty stdout and a fixed usage line on stderr
before store access, stdin, bind or dispatch.

## Authority and execution

Mount only `workflowSession(sessionId: String!): JSON!` with pinned
`vendor/odin-graphql`. Its `execute.odin` writes opaque JSON objects.
Use `gql.v_obj`, never a quoted JSON string or selectable child fields.
Both routes use the same mount, `gql.execute_json`, authorization,
resolver and typed source. CLI executes in process with a fresh local
principal and this fixed document with variable `id` set to string N.

~~~graphql
query($id: String!) { workflowSession(sessionId: $id) }
~~~

Use the Darwin [one-shot protocol](noko-graphql-session-views.md) with
its non-tty token, deadline, backstop, verified loopback URL, exact Host
and bearer, single spent reservation and retirement. Identity failure
returns 401. Keep exchange exit 0, setup or IO failure 1 and timeout 124.
CLI needs no listener, discovery, shell or agent.

Freeze one explicit snapshot grant, private store root, local owner,
N and live session at admission. Owner means the local operator of the
private runner store. Bind the unique principal by address to this
reservation. No client-supplied owner, root, path or fallback permission.
Require both matching authority and filesystem ownership. Never infer
permission from a run number. Preserve every other mount and grant,
including `sessionStatus`, `workflowSessions`, events, progress, health,
family, result and launch. No reciprocal access.

**Invariant for every request prefix.** At most one source call occurs.
It requires complete engine preflight, live matching subject, reservation,
owner, root, grant, Query kind, underlying field and exactly one coerced
string argument byte-equal to frozen N. Check at authorization and again
at resolution. Reject absent, copied, retired or foreign authority before
any store lookup. Preserve `runtime_limits`, whole-document validation,
operation selection, directives, fragments and one raw root before merge.
Aliases confer no rights. A skipped field reads nothing. Charge the call
after `rs_check` and first successful `rs_dispatch`, before invoking the
source with frozen inputs. Publish only after matching confirmed identity,
complete projection and live successful `rs_settle`. Never retry, reuse a
borrow or release partial data after interruption or failure.

## Durable source and wire contract

Keep IO in `odin/runhost`. Share the confirmed read behind
`family_view_read` in `session_views_darwin.odin` without granting family
or result. Accept only verified root rows from `family_read_open` or a
recognized singleton via `session_read_observed`. Never downgrade damage
or arbitrary unsupported formats. Retain private traversal, device and
file pins, binding, plan and policy checks, journal identity, committed
revision, digest, phase, receipt and complete terminal agreement through
final recheck. No joining separate observations, child lookup, origin
search, blob reads, repair, write or worker. Return only typed outcome,
confirmed root ID and terminal cause by value. Reject mismatched IDs.

The complete success object has these keys in text order.

| Key | Value |
| --- | --- |
| `parentSessionId` | JSON null for a confirmed top-level root |
| `rootSessionId` | Confirmed root run ID as a decimal string |
| `sessionId` | Same confirmed ID, never an unchecked argument echo |
| `status` | `completed` for Succeeded, `cancelled` for Cancelled, `failed` for Failed, Step_Limit, Timeout, Stalled, Ambiguous, Exhausted, Internal or Out_Of_Memory |

For a verified nonterminal head use JSON null for `status`. This differs
from Rust's required enum. No evidence distinguishes created, running or
suspended. Reject unknown causes. Omit `workflowId`, `failureKind`,
`currentStepId`, `createdAt`, `updatedAt` and `recoveryLineage` without
equivalent facts. Omit `executions`, `messages`, `variables` and `metadata`.
Never substitute a hash, revision, clock or empty collection. No raw
buffers, pointers, private paths, model inputs, prompts, capabilities,
payloads or credentials on any output or log.

CLI success exits 0 with empty stderr. Extract only the successful engine
field. Default, json and jsonl emit one compact object and LF. Text emits
one line per key with colon, space, JSON value and LF, including
`sessionId: "7"` for run 7.

Keep pinned GraphQL errors. Authorization denial gives `FORBIDDEN`.
Missing, unsafe, corrupt, mixed, stale, unsupported and failed reads give
`RESOLVER` with null data. Preserve typed causes internally. The engine
uses fixed extension codes. CLI maps confirmed absence of the selected
run to `SESSION_NOT_FOUND` and other source failures to
`SESSION_STORE_ERROR` using the request-local outcome only. Missing parts
of an existing run are store failures. For these errors emit one compact
JSON envelope with null data and one error with fixed generic message
and `extensions.code` on stdout in every mode, empty stderr and exit 1.
Local invalid IDs are usage failures. Engine rejection, allocation or
encoding failure exits 1 with no value and fixed stderr
`snapshot unavailable`. Never print raw errors or classify by message.

## Ownership and acceptance after approval

Keep focused Darwin adapters in `odin/cmd/noko` beside `views_server`.
Reuse `runtimesession` unchanged. Put pure admission, status and release
decisions in `odin/sessionsnapshot` so replay avoids Darwin, GraphQL,
runhost and providers. Keep schema and helpers private. Borrow argv and
frozen context through execution. Copy approved values into checked
request storage. Check arithmetic and allocations. Release responses
after rendering, close pins and listener on all paths and wipe credentials
and private scratch. No retained arena or trace slices.

1. Build fresh checked debug and `-o:speed` binaries. In both run all
   six spellings across four output modes. Assert exact bytes, streams
   and exits against independent goldens. Exercise help, order, missing
   ID, bad output, duplicate flags, extra operands, invalid roots, missing
   run, broken store and unrelated dispatch. Test zero, one, maximum,
   overflow, leading zeros, traversal and legacy-only IDs.
2. Commit synthetic runner records through real writers. Reopen after
   pending then success, cancellation and failure. Check singleton and
   family roots, every cause and exact omissions. POST authenticated
   variable queries to fresh real hosts in both builds. Compare parsed
   field to CLI and independent expectations after each change. Test
   swapped bindings, stale receipts, torn journals, symlinks, unsafe
   ownership, unsupported layouts and replacement during final check.
   Verify unchanged store bytes, names, modes and mtimes across reads.
3. Isolate wrong bearer from correct bearer with foreign owner. Count
   source calls and opened IDs with two real runs and an injected reader.
   Require zero for wrong scope, root, principal, session and malformed
   requests. Test aliases, literals, defaults, skips, cycles, duplicate
   arguments, wrong variables, ambiguous operations, repeated and mixed
   roots in both orders, scalar subselections, mutations and other mounts.
   Assert exact engine codes, no private canaries and no launches.
   Check disconnect, replay, deadline and process cleanup.
4. Exercise exact and over-limit body, document, tokens, depth, nodes,
   selections, fragments, aliases and root counts under runtime limits.
   Use reduced test budgets for unreachable response and projection
   limits. Track allocations and descriptors, inject exhaustion at each
   owned allocation and check cleanup without partial publication.
   Compile external consumers in both modes. Require visibility-specific
   failure for private probes. Use pinned `deps.py` before and after for
   existing owners and after for new packages. Check direct and transitive
   imports, replay isolation and absence of GraphQL in runhost.
5. Run a Lean induction proving the prefix invariant, exact grant at
   dispatch and no publication after mismatch or failed settlement.
   Include executable zero and u64 boundary examples. No admits or new
   axioms. Assume truthful engine and reader observations. Native tests
   cover those assumptions, transport and ownership.
6. Model reserve, identify, plan, skip, dispatch, read, project,
   interrupt, settle and retire independently in Quint. Record init,
   operation and inputs. Run seeded traces and deterministic witnesses
   for success, every refusal, foreign ID, wrong owner, repeated dispatch,
   wrong returned ID, cancellation and late settlement failure. Replay
   only inputs from a separate package through production decisions and
   lifecycle. Compare admission, borrow, count, reason, ID, status and
   publication initially and after each step. Require clean replay,
   witnessed divergence for compiled mutants dropping ID equality and
   projecting cancellation as completed, then clean replay again.
   Build failures do not count. Retain seeds and minimize real failing
   traces under tests.

## Integration handoff

Add only `verify:graphql-session-snapshot` to mise.toml and the test
aggregate for all scoped checks. Preserve existing gates, proofs,
dependencies and gitlinks. Use pinned wrappers. Missing prerequisites,
source or required evidence leave a failing gate. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use
`mktemp -d "$root/run.XXXXXXXX"` for isolated HOME, TMPDIR, TMP, TEMP
and synthetic data. Separate builds, traces, mutants and retained logs
under .raven. Clean only owned scratch. Use foreground harnesses, reap
all children and use disposable loopback credentials. No live providers,
personal data, user workspaces, UI or external services.

The verification node records final exits and complete log paths for
both commands.

~~~sh
git diff --check HEAD
mise run --jobs 1 verify:graphql-session-snapshot ::: verify:graphql-session-views
~~~

The coordinator runs `mise run test` on integrated sources. Keep final
acceptance open through independent review.

## Integration notes

Shared files change in three places. `odin/cmd/noko/main.odin` adds one
exact prefix and action branch and one leading serve mode.
`odin/runhost/session_views_darwin.odin` moves the root row read into
`confirmed_root_row`. `mise.toml` adds the task and its aggregate entry.
Rerun `verify:graphql-session-views` after any merge of these files.

The foreign owner case and source call counts are native tests. The
loopback gate runs as one local user. Seeded traces check the model
invariant. Production replay covers the deterministic witnesses.

Native tests replace each pinned store file before the final check. They
use the frame observer of the shared root read. Only tests pass an
observer. `odin/runhost/family_darwin.odin` passes it to the family read.

Unsupported layouts cover a window header, an unknown version and an
unknown magic. The window case rewrites only the header of a normal
image.

Allocation injection covers both allocations owned by the resolver. The
pinned parser does not tolerate a failed token buffer, so engine
allocations are not injected.
