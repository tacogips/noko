# Gmail reads and durable collection

First design under `docs/migration/connectors.md`. Implementation waits for explicit approval from read-only design review. All checks are pending.

## Ownership and evidence

Use one package at `odin/connectors/gmail`. Keep typed requests, admission, page decisions, projection and digest together. Keep Hako SQLite handles and HTTP details private. Expose typed decisions for replay and one bounded execution API. A small branch in `odin/cmd/noko` parses `noko gmail`, supplies trusted context and renders one result. Help and parse errors do no work.

Use `crates/plugins/gmail` at `a5e62e1aa6e2420f1a24de437dcba95ebf516340` as the reference. Compare synthetic requests, results and effect counts against independent goldens from the following sources.

| CLI under `noko gmail` | Evidence and required effects |
| --- | --- |
| `message get --id ID` | `core/src/message.rs` and `core/tests/support/api_contract.rs` specify one empty-body GET to `/gmail/v1/users/me/messages/ID`. Send only `format=metadata` and `fields=id,threadId,snippet`. Return `ok=true` with just those three strings in `data`. |
| `profile`, `labels`, `thread get`, `threads list`, `attachment get` | `cli/src/catalog.rs` identifies query shapes. Use fixed GET paths under the same prefix. Project counts, label IDs and names, thread IDs and member messages, paged thread references, or a message-bound attachment respectively. |
| `messages list`, `messages search`, `collect`, `resume` | Extend the catalog pagination shape to messages. Search requires a query. List returns references and a continuation. Collection follows pages and retrieves missing records. Only collection and resume write the local store. |
| `digest` | Read a committed snapshot locally. Use `read/src/lib.rs` for attachment classification and `read/tests/confinement.rs` for refusal cases. |

Catalog presence alone gives no execution evidence. The reference lacks ingest code. Collection, durability and digest ordering below are Odin decisions. Leave workflow and GraphQL exposure open. Hand typed operations and grant requirements to the registry owner. Preserve catalog and operator order, existing dispatch, dependency pins and proofs. The auth owner supplies account resolution and lifecycle later.

## Admission and isolation

Resolve a closed operation enum. Return `missing` for unknown routes, `invalid` for malformed or duplicate arguments, `denied` for forbidden operations or insufficient authority and `unimplemented` for an admitted read without transport. Deny draft, send, mailbox changes and raw methods. Shipping builds have no provider transport or fixture entry. Never fall back to another command.

Before any request or database open, match a unique trusted principal and account to the requested selector. Require the exact operation grant, Gmail readonly scope and trusted time strictly before expiry. Require separate store read or write authority as needed. Preflight every nested read grant before collection. Recheck authority, cancellation and deadline before each effect and commit. A caller cannot supply authority through arguments, environment, mail or checkpoint data. Refusals produce zero new effects.

Only a test build may bind a fixed synthetic account and parse fixed synthetic OAuth responses in memory. Reject absent, malformed, mismatched, expired or overprivileged responses. Only the harness supplies a numeric loopback listener and private store root. Use the pinned Odin HTTP client with one synthetic bearer header per GET. Disable redirects, proxies, retries and external resolution. Accept no arbitrary URL, file path or header. Use no live services, accounts, credential stores, interactive flows, OCR or user files. Never persist tokens. Keep headers, queries, cursors, bodies and provider errors out of diagnostics.

## Bounds and projection

Accept IDs of 1 to 128 ASCII letters, digits, underscores or hyphens. Encode query values once. Map `first`, `after` and `q` to `maxResults`, `pageToken` and `q`. Default to 25 items. Allow 1 to 100. Cap query and token at 1024 bytes each. Reject empty continuations and cycles including across restarts. Only an absent next token ends a scan.

Proposed ceilings per scan are 100 pages, 1000 message references including repeats, 4096 requests and 64 MiB of response bodies. Bound each invocation to 30 seconds and each request to five seconds including stalled reads. Limit metadata message responses to 65536 bytes, other JSON to 1 MiB and attachment envelopes to 21 MiB. Reject compressed bodies. Enforce caps while reading even without lengths. Bound JSON depth to 32 and output to 1 MiB. Check remaining capacity before arithmetic or allocation. Never truncate a page into success.

Require HTTP 200. Map 401 and 403 to auth failure. Separate other status, transport, timeout, cancellation, limit and invalid response errors. Reject ambiguous JSON, mismatched IDs, empty thread identity and conflicting parentage. Drop unselected fields. For collection use a separate bounded message detail mask for nested MIME parts. Keep part ID, filename, MIME type, size and attachment ID under the owning message. Validate base64url and decoded size against metadata. Treat filenames as data. Never export files.

Inspect at most 15000000 decoded bytes per attachment. Skip known oversized parts before download. Fail a lying size or excess stream. Preserve `skipped_no_download`, `skipped_too_large`, binary `metadata_only` and PDF `skipped_missing_gemini_key` without probing configuration. For text use the first 256000 bytes. Drop an incomplete trailing code point and replace invalid interior bytes. Collapse whitespace. Match invoice or billing, contract, incident, then report case-insensitively. Emit billing, contract, incident_report, report or text_attachment and at most 2000 Unicode scalars. Persist projections only. Produce stable JSON in bytewise thread, message and part ID order with unique counts and previews. Exclude clock, cursor and arrival order.

## Durable invariant

For each collection the visible rows equal the unique projections of exactly the committed page prefix. The head names its next unread cursor or explicit completion. Keep initial and complete distinct. Bind the head to principal, account, operation, query, filters, page size and schema version. Reject mismatched or corrupt resumes before HTTP. A completed resume issues no GET.

1. Load generation, cursor history and totals. Reserve request and byte budgets durably before dispatch so interruption cannot reset limits. Charge outstanding reservations conservatively on recovery. Keep accounting separate from the committed prefix. A budget row is corrupt, and stays unchanged, when a counter is not stored as an integer, the reservation is neither none nor one request that fits what is left, or a recovery could not advance the epoch. A stored collection is corrupt, and nothing of it is shown or resumed, when a value has another type or is longer than the projection writes, ids or attachment pairs do not strictly increase, an attachment has no row, or there are more than 100 pages, 99 consumed cursors, 1000 rows or 2000 attachments for each committed page. A head whose call count cannot grow admits no further read.
2. Stage a whole validated page outside the write transaction. Count empty pages too. Deduplicate by collection and message ID within and across pages. Keep different messages in one thread. Deduplicate attachment downloads by message and attachment ID. Reject inconsistent identities. Preserve the first committed projection.
3. In one Hako SQLite transaction compare generation and input cursor, insert unique rows, record consumed cursor and counts, then advance generation and head. Roll back on stale state, cancellation observed before commit, allocation failure or storage error. Publish only after commit. On uncertain commit reopen and reconcile generation before further work. Never infer rollback from missing output.
4. Stop on failure with a typed nonzero result. Retain earlier commits. Resume from the durable head only. A lost reply may repeat reads of uncommitted data. Cancellation after commit retains that page and prevents further dispatch. Close sockets, join workers and release statements and handles on every exit. Borrow input only through return. Copy retained values before arena reset. Return caller-allocated results with one destroy operation.

## Acceptance gates

- Run real fixture and shipping CLI binaries in debug and `-o:speed`. Assert exit, parsed output, redaction, exact request log and reopened database state per operation. Trap unexpected effects. Exercise every admission failure, cross-account resume, forged fixture switches, expiry between pages and unchanged unrelated help and dispatch.
- Reproduce `fixture-1`, `thread-1`, `synthetic` with an extra payload that must disappear. Check exactly two query pairs and one authenticated GET. Reject `../other`, `a?fields=all`, wrong IDs, missing fields, 401, 403, redirects and 65537 bytes. Exercise exact caps, split and stalled bodies, bad encoding and budget exhaustion. Check a 256001-byte invoice, split UTF-8, a 15000001-byte part and traversal or symlink names with zero file access.
- Collect pages [A,B] and [B,C] with shared threads and duplicate parts. Require three messages and one fetch per distinct part without interruption. Compare digest bytes after reordered input and fresh-process resume. Test empty terminal and intermediate pages, A to B to A cursor cycles, stale concurrent commits, busy or failed writes and interruption before and after commit. Inject cancellation during reads and staging. Track leaks, failed allocations, double frees and retained results after scratch reset.
- Prove a runnable Lean theorem over the page transition. Given a unique prefix and fresh cursor, a valid authorized commit yields exactly the union by key and advances generation once. Every refused transition preserves rows and head. Prove by induction over steps. Run pristine, remove the stale-generation guard and require the named theorem to fail, then restore byte-for-byte and rerun. Reject placeholders and unrelated failures. This proves the model only.
- Check Quint with the pinned Rust simulator. Record `init`, then action and all inputs. Require deterministic ITF witnesses for denial, expiry, duplicate, cycle, cancel, stale commit, restart and completion. Replay decoded inputs through public production decisions from an importing package. Compare decision, dispatch count, keys, totals, generation, cursor and terminal state initially and after every step. Require divergent replay for bypassed grant, ignored cancel, accepted cycle, duplicate insertion and early cursor advance. Reject empty traces and build failures. Preserve seeds and minimize real regressions under tests.
- Compile an external consumer and check transitive sources with the package design dependency helper and actual build flags. Require Gmail from the CLI and pinned HTTP and Hako in their exercised builds. Forbid reverse CLI imports, writers and auth lifecycle code in Gmail. Check private access fails for the intended symbol and fixture injection is absent from shipping builds.

## Integration and evidence

Add scoped tasks in `mise.toml` under `verify:mail-collection`. Include that gate in `test`. Keep existing checks and pinned Raven, Hako SQLite and HTTP build prerequisites. Missing tools, fixtures, witnesses or incomplete logs fail closed.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` per run. Isolate HOME, TMPDIR, TMP, TEMP, fixtures and databases there. Clean only that run on exit. Separate build, trace and evidence directories under `.raven`. Keep verification binaries and generated traces there.

Verification owns foreground `git diff --check HEAD` and `mise run --jobs 1 verify:mail-collection`. The coordinator owns integrated `mise run test`. Record revision, command, final exit status and complete log path per gate. Map each operation to its exercised entry point and observed effects. Leave unverified rows open for independent review.

## Implementation status

This section records what the first implementation covers. Nothing here claims a passing check. The verification node owns every command in the previous section. Rows stay open until it reports a final exit status and a complete log.

Covered by source and by tests that the gate runs.

| Area | Where | Exercised by |
| --- | --- | --- |
| Closed operations, parser, admission, nested read preflight | `odin/connectors/gmail/gmail.odin` | Native tests and real process refusals |
| Exact targets, projection, text summary and category | `project.odin` | Native tests and the loopback provider |
| Page transition and stable digest | `collection.odin` | Native tests, Lean, Quint replay and real processes |
| Hako SQLite head, rows and cursor history with generation compare and swap | `store_darwin.odin` | Native tests, replay reload and real processes |
| `message get`, `messages list`, `messages search`, `collect`, `resume`, `digest` | `run_darwin.odin` | Real fixture driver in debug and `-o:speed` |
| Shipping refusal of every route | `noko gmail` branch in `odin/cmd/noko/main.odin` | Real noko in debug and `-o:speed` |
| Synthetic OAuth responses and loopback transport | `fixture.odin`, `run_darwin.odin`, `tests/gmail/driver` | Compiled only with `GMAIL_FIXTURE` |

The five remaining read routes now run through the same bounded transport in `routes.odin` and `run_route`. Their tests, driver cases and CLI checks follow in a later stage, and the older `unimplemented` expectations for `profile` and `thread get` stay to be updated there.

| Route | Field mask | Output in `data` |
| --- | --- | --- |
| `profile` | `messagesTotal,threadsTotal` | The two counts. The address is never selected. |
| `labels` | `labels(id,name)` | Unique label ids and names. |
| `thread get --id` | `id,messages(id,threadId)` | The thread id and member messages. Each message must name this thread. |
| `threads list` | `threads(id),nextPageToken` | Unique thread ids and the continuation. |
| `attachment get --message M --id A` | `size,data` | Message id, attachment id and size. The bytes are validated as base64url against the stated size, capped at 15000000 decoded bytes, and never exported. |

Every JSON body is checked for duplicate object keys and depth before decoding, on every route. A key written with an escape is refused. Each invocation also stops at 64 MiB of response bodies, and output above 1 MiB reports `limit`.

Still open against the design above.

- Attachment download, the 15000000 byte stream cap, nested MIME part masks and attachment deduplication. Only the text summary and category helpers exist, with native tests, and nothing calls them.
- Durable request and byte budget reservation. This pass keeps per invocation ceilings of 100 pages, 1000 references and 4096 requests, and a 30 second deadline. A restart resets them.
- The 64 MiB response total is per invocation and resets on restart until reservations persist.
- Uncertain commit reconciliation after a lost reply. A failed commit reports `storage` and the next resume reloads the head.
- Tests with injected allocation failure and write failure in the store.
- Workflow and GraphQL exposure.

## Integration notes

The registry owner adds one entry per operation with the effect class read, the grant names `message_get`, `messages_list`, `messages_search`, `collect`, `resume` and `digest`, and the readonly scope. Collection and resume also need the list and get grants and local store write authority. Digest needs local store read authority. The shipping `noko gmail` branch builds no context, so it refuses every valid route as `denied` until the auth owner supplies one.

The auth owner builds `gmail.Context` from verified account state and a trusted clock, then calls `gmail.admit` and `gmail.execute` with an `Env` that names a real transport. That transport does not exist yet. A production HTTPS transport with certificate checks must replace the fixture only after review. Do not reuse the loopback path.

Exit codes are 0 for success, 2 for missing or invalid, 3 for denied, 4 for unimplemented, 5 for other failures and 6 for cancellation.
