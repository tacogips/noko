# Noko discovery contract for Neon review

At `8560d038` the integrated host already routes all four families. Keep dispatch, approval, payloads, permissions, bounds and dependencies fixed. Only the operator table, its existing rendering and validation paths, model, replay and public consumer are in scope. Discovery grants nothing and performs no I/O. Consumers import the public operator package. Entries borrow static data and rendered slices borrow caller storage.

## Ordered identity

Keep the 119 shared operations through worker inspect byte-for-byte in ID order. Append the following segments exactly once. Each row gives the qualified prefix and ordered suffixes.

| Ordinals | Prefix | Suffixes | Group |
| --- | --- | --- | --- |
| 119–123 | `noko.storage.` | put, get, head, list, delete | Storage |
| 124 | `noko.events.` | reconcile | Events |
| 125 | `noko.hook.` | intake | Hook |
| 126–129 | `noko.search-index.` | rebuild, sync, status, query | Search_Index |
| 130–138 | `noko.routine.` | create, inspect, list, disable, set-status, set-overlap-policy, complete, delete, serve | Routine |

For every independent reference ID at position i, exact lookup and `at(i)` return the same complete entry with that ID and operation ordinal i. Require 139 distinct IDs and operations. Unknown keys and invalid indices return an empty miss. Keep `Operation` as u8 and append only Hook, Search_Index and Routine to Group.

Use named segment starts and lengths in each checker. Pin positions independently with literal fixtures. Compare actual neighbors across each join, including delegation to worker and worker to storage. Only `Serve_Routine` ends the table. Replace stale suffix arithmetic and open-ended group predicates throughout. Preserve every current and proposed test name, including both worker names, and all assertions about earlier positions in both Odin test files.

## Metadata and help

Preserve every storage field, descriptor grant, example, limit and result, including streamed get and paged list. Keep the sibling worker, doctor and live S3 restrictions intact. Carry over all proposed entry fields and exact titles. Extend only the existing event limit notes for init with up to 16 source bindings and for deliver and ack with sink and revision after token. Keep unbound forms.

All 15 additions read the store. Their remaining effects, grants and results are fixed below.

* Reconcile writes with Store_Write and returns Json. Require the uncertain head's cursor, token, sink and revision. Retry requires verified absence and no possible effect. Quarantine seals a dead letter. Neither sends nor advances. Exact repeats reuse the decision.
* Hook writes and listens with Loopback and returns Json. Admit one signed request on 127.0.0.1 with matching stdin registration, never a key argument. Preserve both quotas, 8192 header bytes, 32768 body bytes, skew up to 300 seconds and 10000 ms deadline. No delivery or acknowledgement.
* Index commands return Report. Only rebuild and sync write with Store_Write, inside the private index. Status and query require None. Query needs a fresh match, 1–4096 bytes and limit 1–50. No implicit sync or fallback. Plain search remains disposable.
* Routine inspect and list require None. Six edits write with Store_Write. Preserve request IDs, revisions, catalog authority and terminal states. All eight return Json. Serve alone adds listening and potential writes with Loopback and returns Stream. Preserve stdin credentials, bearer, read-only queries or one authorized mutation, one loopback request, 60 seconds and 64 KiB response. No scheduling or launching.

## Acceptance

1. Check the real table against independent Odin lists, the public consumer's 108 base and 31 extension rows, and separately authored Python rows and ordered IDs. Check every prefix, exact effect set, grant, result, limit, syntax and example against the CLI contract. Keep all near misses and test −1, count and count + 1, plus hits at former ends and the new last entry.
2. Compare both root aliases byte for byte with independent Python help, including all examples, repeated Events headings at group changes and the existing storage footer. Check each block once in order. Events family help puts reconcile before occurrence. Verify event and hook leaf blocks, storage and index help aliases, routine and GraphQL help, all index usage refusals and existing corruption controls. Require unchanged scratch tree, silent stdin, no dispatch or secret echo. Measure merged bytes against `root_size()` and require 65536 < size ≤ 131072. Keep 4096-byte leaf checks, exact fits, empty failures for short or unknown requests and rejection of the old root capacity.
3. Retain Lean ordered-reference, append and lookup proofs. Native equality and uniqueness checks establish their premises. In Quint retain `safe`, all named runs and negative keys. Add reconcile, hook, search_index and routine runs with independent full-row lookup and selection witnesses for every addition. Check all 11 ITF fields from init through every step, including miss sentinels. Replay only decoded inputs through production lookup and at. Compare whole storage, index and routine limits. Pin the event excerpts `one event per request` and `body at most 32768` and check both full limits independently in Odin. Preserve earlier comparison rules.
4. Require every trace and witness, malformed trace rejection and all existing mutants. Add dropped reconcile write, dropped hook listen, swapped additions on both traces, both weakened event bounds and writable query. Require successful builds, original success, mutant exit 1 with `MISMATCH` and restored original success. Include a routine grant or effect divergence. Keep memory tracking, cleanup and both `none` and `speed` modes.
5. Verification owns the composition and pin audit, seven preflights and unchanged eleven-target gate covering Soko, packages, discovery, Raven, reconciliation, delivery, hook intake, occurrence, search index, search operator and routines. Keep SQLite, Hako, Miko and the real odin-graphql pin. Use isolated offline fixtures and retain traces and binaries under `.raven`. Record final exits and complete log paths. Missing evidence leaves acceptance open.
