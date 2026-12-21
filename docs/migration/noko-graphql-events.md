# R6 confirmed session events

First design only. Implementation requires explicit approval from read-only
design review. Extend the [one-shot runtime](graphql-runtime.md) on Darwin.
The [local events contract](noko-session-events.md) remains authoritative.
Other R6 operations stay open.

## Launch and schema

Accept exactly `noko workflow serve --runtime N --store ROOT --once --events`.
Use the existing canonical positive u64 and absolute root checks. Freeze both
operands before startup. Reject duplicate, misplaced or extra arguments with
exit 2 before stdin, bind or store access. Document the opt-in in offline
runtime help and the existing runtime entry. Update exact discovery and help
expectations together. Keep the original invocation status-only. Leave work,
catalog, file serving, CLI reads and operator ordinals intact.

Mount only this query on the events launch.

```graphql
type Query {
  sessionEvents(after: Int! = 0, limit: Int! = 32): SessionEventPage!
}
type SessionEventPage {
  sessionId: String!
  headRevision: String!
  nextAfter: String!
  hasMore: Boolean!
  events: [SessionEvent!]!
}
type SessionEvent {
  revision: String!
  kind: String!
  serial: String
  attempt: String
  outcome: String
  cause: String
}
```

Apply variable defaults before argument defaults. An absent nullable variable
uses the argument default. Reject explicit null, missing required variables,
wrong types and overflow. Check signed values before conversion. Accept after
from 0 through 4096 and limit from 1 through 64. Zero limit never defaults.
No request can supply a run, path, grant or head.

## Admission and single snapshot

1. In `odin/cmd/noko/runtime_*_darwin.odin` branch after launch validation.
   Use the shared Oneshot host, identity checks and pinned
   `serve_one_with_executor`. Preserve non-tty stdin with 64 lowercase hex
   bytes, LF and EOF, ephemeral IPv4 loopback and URL-only announcement.
   Reserve the attempt before transport. Require one matching Host and one
   matching bearer with the existing comparison. Identity failure gives 401.
   Disconnect and denial consume the attempt.
2. Use pinned `gql.mount` and `gql.execute_json` for events. Keep
   `execute_single_json` on the existing routes that forbid aliases.
   Use runtime_limits unchanged. Keep the 32 KiB body, 8 KiB document,
   64 KiB response and one root budget. Let the engine select operationName,
   plan every operation, coerce arguments, expand fragments, evaluate
   directives and authorize before resolution. Never inspect query text.
   Check the exact non-null host principal, Query, underlying field name
   and both coerced Int bounds even for skipped or unselected paths.
   Preserve engine validation, coercion and limit errors. Deny out-of-range
   Int values in authorization. No preflight callback opens state.
3. With root_fields = 1 the pinned planner (`plan.odin` walk_sels) charges
   every raw root field occurrence across all operations and root-level
   fragments. It does so before field merging and before authorization.
   Any second root occurrence fails planning with RESOURCE_LIMIT
   (root_fields) and zero reads. This covers repeats of the same response
   key, equal selections, root-level fragment merges, conflicting root
   cursors, distinct root aliases, and two operations that each hold a root,
   even with a valid operationName. Root-level merging is not available
   and is never required. A single root alias is valid. A sole skipped
   root gives empty data and zero reads. Nested aliases and nested field
   or fragment merges succeed and project from one page. Authorization
   sees at most one planned root key per request, so a mixed valid and
   denied pair never reaches a second callback. Never select a page from
   the first authorization callback.
4. Recheck the resolver inputs. Require successful runtimesession identify,
   check and first rs_dispatch on a live borrow. Count immediately before
   the only call to `runhost.session_events(ROOT, N, after, limit)`.
   Refuse reentry. Never call session_read separately. Retain the local
   binding, receipt, policy, entire sealed stream and final pinned rereads
   including identity, chain, head and terminal agreement. No prefix success,
   speculative rows, retry, status fallback, cache or second reader.
5. For confirmed H require after ≤ H. With B = max(1, after) return
   C = min(limit, H − B) rows at revisions B + 1 through B + C in order.
   nextAfter is B + C when C is positive and after otherwise. hasMore
   equals B + C < H. Header-only and at-head reads succeed empty.
   A later request confirms anew. Numeric cursors cannot detect coordinated
   rollback or guarantee lineage across replacement.

## Ownership and failure

Keep the schema, injected read and arena projection private to the command.
Keep the existing session wrapper unchanged. Put the pure typed admission
and publication decisions in a small `odin/eventquery` package so replay
can import them without Darwin, transport or store dependencies. Use these
same decisions in authorization, resolution and settlement. Keep runhost
as the sole page owner and source of CLI spellings. Share a narrow typed
row projection over its private name helpers with the CLI. Preserve decimal
strings, null serial and attempt without a key, and null outcome and cause
for None. Never serialize unused slots, records, refs, hashes, paths, logs,
payloads, prompts or results. Never invoke the CLI or parse its output.

Borrow launch storage, schema arrays and principal through synchronous
execution. Runhost closes descriptors and returns an inline value. Copy
dynamic values into checked request arena allocations. Retain no slices.
Settle a grant once with success only after confirmed projection. Missing,
denied, damaged, stale or beyond-head reads and failed projection give
resolver Failed with RESOLVER and null data. Preserve engine allocation
and output limit errors without partial pages or redispatch. Never include
input or storage details in diagnostics. No create, repair, lock, sync,
launch or write to the store.

Settle interrupted grants unavailable before finish. Transport owns the
socket and response. End the borrow before releasing listener then service.
Wipe the token on orderly exit. Keep handled exchange exit 0, setup or IO
failure 1, deadline 124, 60 second lifetime and 61 second hard alarm.
Hard termination relies on kernel cleanup.

## Acceptance after approval

* Build fresh debug and `-o:speed` CLIs. For each use private synthetic
  runhost fixtures with two runs and disposable tokens. POST real JSON to
  each fresh listener. Require HTTP 200 without errors on success. Compare
  every selected key, type, null and ordered row with `noko session events
  ID --store ROOT --after N --limit N` on the same quiescent image.
  Check H = 1 with after 0 and 1. At H = 5 and limit 2 expect [2,3],
  [4,5], [] with cursors 3,5,5 and only the first hasMore true.
  Cover short final, 64 rows, all tags, reused ticket with changed attempt,
  nonterminal and terminal heads. Append behind a barrier and resume from
  the former head. Reject the journal advance before receipt publication.
* Exercise omitted, defaulted and supplied variables, literals, null,
  negative, fractional, string, Boolean, duplicate and overflowing inputs.
  Cover 0, 1, H, H+1, 4096, 4097 and limits 32, 64, 65. Distinguish
  in-range beyond-head failure after one read from zero-read admission errors.
  Check named selection, missing and unknown names, mutation, subscription,
  status, work, raw fields, ID overrides, skipped invalid branches and
  fragment cycles. Expect RESOURCE_LIMIT (root_fields) with zero reads for
  mixed valid and denied operations in both orders, two operations with
  roots, repeated root aliases, equal root selections, root-level merged
  fragments and conflicting root cursors. Expect success from one page for
  a single root alias, nested aliases and nested merged fragments. A single
  denied operation fails in authorization with zero reads. Assert exact
  engine outcomes and read counts through the production executor with a
  counting reader that would return a different head on a second call.
* Check foreign principal, wrong or duplicate Host and bearer, malformed
  framing, JSON and budgets, amplified response, disconnect, slow client,
  expiry and listener closure. Check missing root, unsafe modes, symlinks,
  swapped runs, stale receipt, damaged checksum, later frame corruption
  past limit one and broken seal even at head. Require CLI denial too.
  Compare names, bytes, inode, modes and mtimes before and after stable
  reads. Assert no launches or synthetic canary leaks. Track allocations,
  inject failures, check descriptors and reap every process.
* Run pinned deps.py before and after on affected existing packages and
  on the new package once present. Check direct imports and compiler closure.
  Keep eventquery free of host, store, GraphQL and command imports. Keep
  GraphQL out of runhost and runhost out of flowapi. Compile an external
  consumer of the public decisions and projection. Require private access
  probes to fail for the expected reason.
* Run a Lean theorem over a request trace. Prove that publication implies
  authorized bounded inputs, one selected dispatch for the launch identity,
  successful confirmation and projection of that dispatch alone. Prove
  denial or failed confirmation yields no page and calls never exceed one.
  Run boundary vectors against native decisions. No admits or new axioms.
  Assume engine preflight and local confirmation. Test both separately.
* Model init, check, dispatch, settle, interrupt and finish in Quint.
  Record all action inputs. Require seeded traces and deterministic witnesses
  for late denial, invalid bounds, skipped root, success, failed confirmation,
  interrupted grant and second dispatch refusal. Replay decoded inputs
  through production eventquery decisions and rs transitions from a separate
  package. Compare acceptance, effective arguments, borrow, admission,
  dispatch count, settlement and publication at init and each step.
  Require clean replay then observable divergence for ignored principal,
  zero limit defaulting, second grant and publish on failed confirmation.
  Build errors never count. Preserve seeds and minimize real failures under
  tests. Keep existing proofs, replay and rejection controls intact.

## Integration handoff

Add `verify:graphql-events` in mise.toml and the test aggregate with the
existing Raven wrapper. Fail closed on missing pinned tools, fixtures or
checks. Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing
HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for private HOME, TMPDIR, TMP,
TEMP and fixture data with separate subdirectories. Separate build, trace
and mutant paths under .raven. Clean only owned scratch. Use foreground
processes and test loopback only. No personal data, credentials, providers,
external services, UI, dependency or gitlink changes.

The verification node owns `git diff --check HEAD` and
`mise run --jobs 1 verify:graphql-events ::: verify:graphql-runtime ::: verify:session-events`.
Record final exit status and complete log path for each. The coordinator
runs `mise run test` on integrated sources. Leave acceptance open pending
evidence and independent review.
