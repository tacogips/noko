# R6 confirmed session comparison

First design only. Implementation waits for explicit approval from read-only
design review. Apply [R6](runtime.md#r6-expose-the-same-operations-through-a-bounded-service),
the [runtime host](graphql-runtime.md) and the [pair contract](noko-session-diff.md).
The historical service checked roots across operations. This mount narrows
that policy to one comparison. It adds no general session access.

## Launch and authority

Accept exactly `noko workflow serve --session-diff LEFT RIGHT --store ROOT --once`
on Darwin. Accept `noko workflow serve --session-diff --help` offline with
exit 0. Show the syntax, stdin format, example below, limits, refusal rules
and equivalent CLI. Keep any-position catalog precedence. Dispatch only a
leading mode flag in a separate branch. Reject mixed modes, extra grants,
duplicates, missing operands and bad spellings with exit 2 before stdin,
bind or store access. Use the CLI checks for canonical positive decimal u64
IDs and one absolute store root. Allow self comparison. Freeze the ordered
pair and root from argv. No defaults, environment override or request selector.

Use dedicated Darwin files in `odin/cmd/noko`. Reuse the runtime one-shot
driver, signal handling, deadlines, token reader and pinned transport.
Arm the 60 second lifetime and 61 second backstop before blocking.
Require 64 lowercase hex bytes, LF and EOF from non-tty stdin. Bind verified
IPv4 loopback on port zero. Announce only `http://127.0.0.1:PORT/graphql`
and LF. Require exactly one matching Host and one matching bearer header
with the existing full-length check. Return 401 on authentication failure.
Spend the attempt before serving even on disconnect or rejection. No retry.
Keep runtime exit rules including startup failure 1 and timeout 124.

## Admission and projection

Mount only the non-null argument-free query field `sessionDiff`.

    query Compare {
      sessionDiff {
        left { sessionId revision terminal rows }
        right { sessionId revision terminal rows }
        compatible equal definitionChanged policyChanged terminalChanged
        added removed changed unchanged
        entries {
          kind step wave item occurrence left right leftFailure rightFailure
          leftAttempt rightAttempt leftIssuances rightIssuances resultChanged
        }
      }
    }

Use pinned `gql.mount` and `gql.execute_single_json`. Compile the envelope,
operation name, every operation, fragment graph, expanded selections,
aliases, directives, variable types, defaults, arguments and request budgets
before store IO. Authorize every root against this host's exact principal,
query kind and field. Set `root_fields` to one across the document.
Require one occurrence and one included root. Reject aliases at any depth,
merged duplicate roots, excluded roots, other operations even with a valid
operationName, and forbidden fields hidden by directives. Allow valid
fragments and conditional child selections. No second parser or fallback.

Start from `flowapi.service_limits()`. Keep 32 KiB body, 8 KiB document,
1024 tokens, depth 12, 512 input nodes, 128 selections and 32 expansions.
For this mount alone allow 512 container entries for two disjoint sets of
256 rows. This shared engine limit also applies to input containers.
Cap result and projected nodes at 16384 each and response at 512 KiB.
Each entry needs one object and 14 scalars. Check the full selection at
maximum cardinality including framing and fixed labels. Check request
limits before dispatch and actual sizes with checked arithmetic before
publication. Reject overflow or budget exhaustion without partial data.

For the selection above require structural equality of `data.sessionDiff`
with `diff` from `noko session diff LEFT RIGHT --store ROOT --output json`
at the same confirmed heads. Preserve array order and GraphQL selection
order. IDs, revisions and attempts are decimal Strings. Terminal, kind,
state and failure labels are CLI Strings including `none`. Flags are
Booleans. Coordinates, row counts, issuances and alignment counts are
checked Int values. Only the four alignment counts are nullable, exactly
when incompatible. Entries is a non-null list of non-null objects.
Keep numeric tuple and occurrence order for aligned differences and separate
ordered sides for incompatible definitions. Never sort, truncate, recompute
equality or infer correspondence. Different revisions alone need not differ.

## Read and lifetime invariant

Keep pure grant and publication decisions in `odin/diffgraph`. Use scalar
inputs and no host, store, transport or provider imports. Keep schema storage,
authority, value conversion and the read adapter in the command. This lets
external replay exercise the production decisions without a listener.
Use `runtimesession` unchanged for every lifecycle transition.

* Dispatch requires valid launch scope, exact identity and root, live
  admission and borrow, idle read and zero dispatches. Recheck at resolver
  entry. Only accepted `rs_dispatch` may invoke
  `runhost.session_diff(root, left, right, allocator)`, once. Invalid
  requests perform zero reads. No CLI parsing, independent status calls,
  extra queries, writer acquisition, creation, repair or sync.
* Trust only a successful owner with matching ordered IDs and confirmed
  nonzero revisions. Inherit the shared lock, both pinned reads, sealed
  stream and receipt checks and final fence. Busy, denied, missing, dirty,
  torn, stale or mismatched evidence on either side fails the whole read.
  Never classify an unavailable pair. Confirmation assumes cooperating
  local writers. It promises no freshness after lock release.
* Copy only the listed fields into checked arena storage. Use public
  sessiondiff labels and exhaustively check cause spellings against CLI
  output. Reject unknown values. Release the owner with
  `runhost.session_diff_release` on every path. Retain no borrowed slices.
  Settle once while granted. Require successful settlement and complete
  conversion before returning a value. Otherwise return resolver failure
  with null data and fixed `RESOLVER` error. Preserve engine and transport
  rejection codes. Seal the bounded response before sending. Never send
  a second response after a short write. A peer may retain accepted bytes.
* Keep argv, schema and principal stable through synchronous execution.
  Finish or abort through the wrapper. Release response, arena, sockets
  and mount storage and wipe token storage on orderly exit. Hard exit
  relies on kernel cleanup. Never echo input in diagnostics.

## Required evidence

1. Check a runnable Lean theorem over arbitrary ordered IDs and admission
   predicates. Prove a successful publication implies exactly one granted
   read, successful confirmation for the bound pair and complete projection.
   Prove refusal cannot publish and a spent attempt cannot grant again.
   Use no admissions or new axioms. Assume reader correctness and engine
   validation. This does not prove native IO or serialization.
2. Model attempt, identity, compilation, grant, confirmation, settlement,
   cancellation and publication independently in Quint. Record init and
   each action with inputs. Require deterministic witnesses for self,
   unequal, reversed mismatch, stale side, mixed document, wrong principal,
   duplicate dispatch, allocation failure and abort before publication.
   Replay named and seeded ITF paths from inputs through public production
   decisions and wrapper transitions. Compare acceptance, phase, borrow,
   read count, ordered IDs, outcome and publication after every step
   including init. Require clean passes before and after isolated mutants
   removing identity, spent, ordered match or confirmation checks. Require
   each mutant to fail its intended assertion. Retain seeds and minimize
   real divergences for regression tests under tests.
3. Compile an external consumer and negative private access probe. Check
   direct imports and pinned package `deps.py` closure for diffgraph.
   Forbid cmd, runhost, runstore, operator and vendor. Check the command
   consumes diffgraph and public runhost. Track allocations and descriptors,
   fail each acquisition, poison released inputs and repeat failures.
   Count calls at the resolver boundary including injected mismatched owners.
4. Run real debug and `-o:speed` binaries against fresh private stores
   made by production writers. Use a fresh process and actual authenticated
   loopback HTTP for each comparison. Compare complete JSON with both CLI
   orders and independent expected values. Cover self, distinct equal runs,
   parked questions, before and after continuation at two revisions,
   permission failure, changed same-size sealed output, incompatible plans,
   empty and maximum lists. Check only recorded result changes appear.
   Test denied store access separately from a confirmed failed run.
5. Exercise real lock contention, absent and torn receipts, swapped binding,
   stale revision, damaged seal and dirty staging on either side. Require
   CLI refusal and no GraphQL comparison. Compare names, identities, modes,
   sizes, modification times and bytes before and after each read.
   Check valid fragments and variables plus malformed argv, framing,
   token, duplicate headers, JSON, operation selection, cyclic fragments,
   skipped forbidden roots, aliases, duplicate fields at root, invalid
   directives, input types, resource arguments and budget boundaries.
   Assert zero reads for preflight refusals. Test disconnect, slow reader,
   deadline and second connection refusal. Scan raw responses including
   headers, stdout and stderr for synthetic path, prompt, question, grant,
   credential, header value, hash, payload and raw result sentinels.

## Integration

Limit edits to this contract, dedicated package and proof fixtures, route,
mode help, tests and task wiring. Preserve discovery entries, ordinals and
verified help bytes outside the new mode. Leave file, catalog, sessionStatus,
workList, work APIs and the sessionEvents lane untouched. No gitlink,
reader, shared wrapper or dependency changes. Keep existing gates independent.

Add `verify:graphql-diff` in mise.toml and the test aggregate. Require pinned
tools and fixtures. Fail closed on missing prerequisites or incomplete runs.
Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for isolated HOME, TMPDIR, TMP, TEMP
and synthetic fixtures. Separate owned build and trace paths under
`.raven`. Clean only owned run artifacts. No live providers, secrets,
user workspaces, UI or external services.

After approval and implementation the verification node runs once in foreground.

    git diff --check HEAD
    mise run --jobs 1 verify:graphql-diff ::: verify:session-diff ::: verify:discovery

Record source and dependency revisions, final exit status and complete log
path per command. The coordinator runs `mise run test` on integration.
Keep independent final review open until evidence is complete.
