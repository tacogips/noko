# Durable session log projection

First design on `8560d038`. Implementation waits for explicit Neon approval.
No checks have run. Keep the [report](noko-session-export-logs-monitor.md),
[activity](noko-session-activity.md) and [journal event](noko-session-events.md)
contracts except for the native logs gap below.

## Observable rule

At `a5e62e1a`, `src/commands/session/inspect.rs` walks snapshot executions.
`crates/core/noko-session/src/model.rs` distinguishes a missing
`recentBackendEvents` key from a present JSON value.
`tests/integration/cli_list_envelopes.rs` closes the store and checks the
nested event in a running execution. Runner execution recovery fills a
missing key from nonempty handover evidence and preserves existing values.
The separate SQLite receipt table in `noko-store-sqlite/src/backend_events.rs`
orders by sequence within session and execution. The server's
`builtin_execution/local_host/receipt.rs` skips heartbeats and keeps 20.
Those receipts can contain private conversation IDs. Never dump that table.

For a confirmed run let D be committed dispatches in first Dispatch order.
For each full run identity, ticket and attempt in D, emit exactly one value
if its metadata key is present. Skip only absence. Keep retries distinct,
including failed, replaced and open attempts. Preserve duplicates and inner
order. Never flatten, sort by time or infer events from status. Preserve
the existing renderer's present null, scalar, empty and nested array cases.
For example, two output callbacks on one attempt and a warning on another
with an absent execution between them give one compact line ending in LF.

~~~json
{"logs":[[{"kind":"output"},{"kind":"output"}],[{"kind":"warning"}]]}
~~~

## Recording boundary

The native store here is the sealed run journal and host files.
`report_observe` collects attempts and `report_project` sets only step and
status. Neither result bytes nor structural Progress records are metadata.
`progress_emit_evidence` receives typed callbacks but `mon_drain` and
`progress_stamp_time` retain only a folded instant on disk. It cannot
recover kind, multiplicity or order. Leave old runs without metadata.
Keep Hako SQLite and odin-graphql pinned. Add no database or Turso path.

* Capture the same admitted batch as the time fold in `mon_drain`, including
  Progress, Liveness and Ignored dispositions. Require live generation,
  full key and consecutive sequence. Discard the damaged batch on gap or
  ring loss. Exclude stale, stopped and inactive input, start signals,
  ticks and synthetic progress. Keep the final joined drain. Clock absence
  does not erase a class. Use a closed enum mapping Output, Snapshot,
  Warning, Usage and Other to their lowercase names. Other stays coarse.
  Each public object has only `kind`. Never retain text, lengths, raw JSON,
  identifiers from providers, prompts, results, secrets or environment.
* Define native `recentBackendEvents` as the last `RECENT_EVENT_LIMIT`
  (20) admitted classes across committed batches for that dispatch,
  oldest retained first. A nonempty batch carries its last 20 in sequence
  order. Folding these suffixes gives the same result as trimming once.
  No batch means no update. Never truncate the outer list or a JSON value.
* Freeze pending classes with the exact next owning journal record before
  publication. Require a matching dispatched key, including settlement.
  On Replace_Reserve use the old record key, never the new engine key.
  Require paired usage to agree with the old owner. Do not transfer pending
  data across attempts. Retry identical bytes for the same append and
  consume once on acknowledgement. Uncommitted callbacks do not survive
  a crash. Keep scheduling, time folding, usage and receipt decisions intact.

## Storage and confirmation

Use one optional immutable companion per selected monitored entry with a
nonempty batch. In runstore reserve distinct named versions for logged
plain and timed evidence using the existing body sizes and checksums.
For pairs use the logged plain primary inside the existing pair commitment.
Keep reserved bits zero, old encodings byte exact and unknown versions
invalid. Reuse the codecs and chain checks. The committed version requires
the companion even at the last revision. Legacy versions never select one.

In runhost derive its private name from the full evidence commitment
(outer commitment for pairs). Encode a fixed versioned body with magic,
revision, journal digest, evidence commitment, full owning key, last
callback sequence, count and 20 fixed class slots followed by a SHA-256
checksum over the body. Use existing little-endian widths and key codec,
positive count through the limit, distinct nonzero tags and zero slack.
Check arithmetic before indexing. Require increasing sequences within an
attempt and allow a skipped prefix only for a full retained suffix.
Publish with the existing private write-and-compare protocol before the
entry and journal append. Refuse conflicts and propagate failures. Ignore
unselected crash debris. This assumes immutable private files, as does the
monitor chain. Checksums cannot defeat coordinated store rewriting.

Only the Logs request collects companions. Thread this intent through both
report passes. Reuse the validated monitored chain walk with an optional
private collector. Match its header, revision and journal digest to the
same committed replay. Join each selected entry to its exact journal
record and already dispatched agent attempt, before closing that attempt.
Reject missing, duplicate, foreign, late or ambiguous joins. Validate the
entire history even after suffix eviction. Recheck pinned private files,
root and host, and include the chain tip and ordered companion commitments
in confirmation so same-revision drift discards staged output.
Never enumerate loose logs, repair, lock, sync, launch or write the store.

Keep the bounded fold and publication decision in pure `sessionreport`.
Runhost maps checked facts, copies borrowed inputs before callback return
and builds canonical JSON from enum names once per present row. Populate
`Report_Execution.has_events` and `events` together. Reuse `report_logs_json`.
The report allocator owns those strings through staging. Wipe and free
them in `report_run_release` including partial construction. Zero failed
owners, wipe scratch and close pins on every exit. Keep descriptors and
wire helpers private. Preserve public readers, export, monitor, health,
events, GraphQL and HTTP behavior. None depends on companion reads.

Keep existing usage exit 2, success exit 0 with empty stderr and failure
exit 1 with fixed diagnostics. Distinguish missing required evidence,
corrupt bytes, mixed identity, stale confirmation, unsupported layout,
policy, limit and IO. No partial stdout before confirmed publication.
A failed output write may transfer a prefix and must never retry.

## Acceptance after approval

1. In checked and `-o:speed` builds use the local synthetic monitored
   fixture from session activity through real callback admission, production
   recording and close. Reopen with a fresh real `noko session logs ID
   --store ROOT` process, also with explicit JSON. Independently predict
   exact bytes from varied callback scripts. Check exits, both streams,
   repeated reads, running and settled heads, paired completion, same-ticket
   replacement, absent neighbors, duplicates and 19, 20 and 21 events
   spanning commits. Include a latest-time-only legacy run and preserve
   every zero-event and controlled JSON case. Never seed successful files
   by hand. Require different inputs to change the captured output.
2. Test loss, stale generation, retry, crash before selection, reopen and
   final drain. Remove, truncate, extend, flip and swap required evidence.
   Recompute checksums for wrong identity, ticket, attempt, sequence,
   tag and padding. Damage an evicted batch. Force drift between passes.
   Require the intended refusal with empty stdout and recovery after
   fixture restoration. Compare inventory, bytes, modes, inodes and mtimes
   around reads. Check no launches, private canaries, allocation cuts,
   descriptor balance, bad memory as fatal and output failure. Keep
   non-log goldens and timed, plain and pair corruption assertions intact.
3. In Lean prove by induction that folding bounded batch suffixes per key
   equals the last 20 of the ordered admitted concatenation. Prove confirmed
   publication equals the stable present subsequence of D and any latched
   failure or failed confirmation yields no publication. No holes or new
   axioms. Native IO, key decoding and redaction need independent tests.
4. In Quint record init, operation and all inputs. Witness absence, duplicate
   classes, overflow, changed attempt, replacement, mismatch after success,
   drift, release and successful publication deterministically. Add seeded
   exploration. Replay ITF from a separate consumer through the production
   Odin fold and decision using inputs alone. Compare ownership, ordered
   values, presence, failure and publication at init and every step.
   Require clean baseline and actual step divergence for a compiled mutant
   ignoring attempt identity. Build failure or missing traces cannot pass.
   Retain seed and minimized replayable regressions under tests.
5. Extend `verify:session-reports` through the normal mise test aggregate.
   Keep all tasks, counts except genuine additions, proofs, witnesses,
   mutants, private probes and transitive package guards. Check dependencies
   before and after. Keep IO and vendor imports out of sessionreport.
   Use pinned mise tools and AGENTS isolated build roots with private
   synthetic data and generated traces and binaries under `.raven`.
   Verification owns the supplied diff and scope checks and the serial
   session reports, activity and events gates. Record each foreground exit
   and complete log path. Incomplete evidence stays open. The coordinator
   runs the full suite. Neon checks hardcoding, readability, product
   behavior, proofs and test integrity and reports remaining gaps separately.
