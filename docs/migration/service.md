# Service and plugin migration decisions

[Source lines](service.tsv) assign each unchecked item in the two P6
plans at a5e62e1 to its lead review. All seven reviews remain open for Odin.
The original plans are chronological journals. For example, the server
note at 903 precedes owned ingress at 905 and the plugin note at 1162
precedes durable Gather recovery at 1171. Use later corrections (including
server 969 and plugin 1221) when reconstructing behavior. Preserve the
recovery tests even when an earlier blocker was fixed.

Start catalog and records independently. Expose read-only discovery next.
Enable dispatch after durable recovery and route selection pass. Add replay
and individual providers independently after dispatch. Run build checks at
each merge. Keep every unavailable operation out of the executable catalog
and report its reason in inspection. Riela references use 627cecc.

## catalog

Compile an immutable manifest of operation IDs, input and output contracts,
origin digests and required grants. Keep mutable source names for editing.
Pin resolved content and grants for execution. Resolve a package parent,
local parent and shared child in one fixture. Edit the child between
inspection and launch. Require either the exact approved revision or a
stale-selection error before any effect. Reject conflicting registrations,
reserved built-ins and missing grants without network access. Compare
the compiled list against CLI discovery and GraphQL permissions.

See Riela design-docs/specs/node-addon-catalog-and-chat-reply-worker/authoring-and-resolution.md
lines 24–38. Preserve editable references while keeping credentials in
the host. Use one typed command for each operation across adapters.

## records

Use a dedicated owner process for a private store. Clients send bounded
record operations through that owner. Reject untrusted database paths
and test competing owners, alias paths and journal recovery at startup.
Do not port the Rust VFS experiments or Swift revision encoding. Use a
monotonic revision per record with a deletion fence. Race two clients on
the same revision, interrupt sync, restart and require one consistent
winner or the previous state. A stale writer cannot recreate a deleted
entry. Separate disposable cache rebuilds from durable workflow records.

Bound query work and result bytes independently. Exercise cancellation
inside the scan, multiline patterns, Unicode, reserved gateway keys,
oversized values and renderer output. Use Hako for indexed text candidates
only where recall is preserved. A short Japanese substring or a pattern
without a mandatory literal needs a bounded scan. Report incomplete results
explicitly. Test the renderer through an actual workflow call.

## entry

Keep the existing flowapi file view read-only. Introduce a separate
service adapter over the same command handlers as the CLI. Derive the
principal from the authenticated channel. Reject user-supplied identity,
cross-origin browser writes, stale revisions and insufficient scope before
dispatch. Test discovery, launch, cancellation and answering through a
loopback listener with separate profiles. Compare resulting state and
diagnostics across CLI and GraphQL. Retire exact SDL equality.

The first generation-aware entry is a separate opt-in mode for one trusted
parent. It serves only the authorized read-only session status over a bound
loopback listener. The parent allocates a strictly increasing generation and
a fresh bearer for each launch, and control end of input revokes admission.
The design is [noko-service-generation.md](noko-service-generation.md).
No write route exists in it.

Compare Riela design-docs/specs/design-rielaapp-web-server-http-transport.md
lines 288 and 349. Expose credential readiness without revealing values.
Test service restart after a failed configuration update.

## dispatch

Bind a generation, route, output contract and launch intent in one durable
claim. Stage delivery after commit. Validate ownership again at settlement.
Use deterministic barriers to observe a second contender waiting while
the first owns the claim. Expire the first worker, then deliver its late
result. Require zero late publications and one accepted result. Interrupt
each side of a handover and resume with an outstanding question. A worker
whose shutdown timed out retains an unknown disposition until reconciled.

Use Riela design-docs/specs/design-work-runtime-consolidation.md lines
74–86 to compare reservation and launch. Repeat with mixed local and
external fanout. Reorder completions, restart after one accepted child,
and replace a settled worker. Gather each accepted index once in authored
order. Count actual worker starts and outgoing messages.

## replay

Replace implicit publication context with explicit immutable receipts
keyed to source run, attempt, revision, reviewed inputs and ancestry.
Exercise fresh rerun and selective reuse through the same handler. Change
an ancestor after validation, omit a receipt, supply a forged overlay and
race review publication against lease expiry. Each invalid reuse must
fail before dispatch. A fresh run cannot inherit findings by accident.
A valid reuse preserves reviewed variables and records its provenance.
Check this again after restart from the CLI and GraphQL.

## provider

Use the [connector cases](connectors.md) per operation. Test runtime-owned
chat reply deduplication, X rule changes, article and chunked attachment
retries, Gmail reads and mutation redaction, Notion outbound requests,
index collection through the public transport and AI pricing, generation
and transcription separately. Reject ambiguous canonical keys before
sending. Replace Swift key ordering with explicit duplicate rejection.
Race credential renewal against expiry and verify the persisted choice.
Use recorded fixtures and loopback services by default. Keep live coverage
separate and require explicit authorization for external effects.

## build

Retire Cargo, Clippy, Swift and legacy workspace repair tasks. For each
candidate record the exact source tree, submodules, isolated run, passing
baseline, failing targeted mutation, Raven Lean and Rust Quint evidence
where applicable, executable consumer test, mise run test result and
independent Neon decision. A disk failure, stale proof, shared evidence
directory or missing result leaves the affected review open.
