# Local web integration

First design, pending independent Neon approval. No implementation or verification result is claimed.

At `8560d038`, the five conflicted paths are additions. The pinned `main.odin` and `local_main.odin` retain native work and workflow GraphQL dispatch and the storage doctor. Keep the prepared top-level `serve`, `instance` and live environment branches distinct. Preserve SQLite, Hako, Miko, odin-graphql `fe4816f`, every pin and task. Leave the index, vendor, manifests and handed-off sources untouched.

Start with `nkwebsurface`. Reconcile all ten sections of `ODIN-HANDOFF-conflicts-index.md` against the shared `nkliveenv` ancestor, including editor and worker changes absent from markers. Limit implementation to the five files below, necessary adjacent host and client glue and the new native test. Retain public APIs and the existing feature contracts.

## One request selects at most one operation

In `webhost/serve_darwin.odin`, run `parse_head` then `localweb.admit` once. Preserve rejection order for framing, loopback peer, bound Host, decoded path, method, cap, duplicate or mixed headers, bearer and browser checks. Only refine `Unknown_Api`. Use the existing matchers on the original method and target. Keep one selection per connection. A match owns all subsequent errors. Never retry another handler based on a body, grant or failed lookup.

| Owner | Selection and required outcome |
| --- | --- |
| [Console](noko-web-console-reads.md) | Preserve all six GETs through `wr.recognize` and `wr.gate`. Check canonical spelling, zero body and optional profile before lookup. Return one complete authorized snapshot. Preserve empty sources, distinct source, instance and session 404s and environment 409. No mutation or reload. |
| [Instances](noko-web-instance-actions.md) | Keep `select_write` for the six POSTs. Reject noncanonical matches with `invalid_path`. Require `admit_write` before `writes_disabled`. Parse typed body and ID errors separately and recheck live publication before the callback. Preserve generation, single flight, idle reload and exact instance or session cancellation. |
| [Editor](noko-web-editor.md) | On a mount use `we.match` for four POSTs and three GETs. Require `write_admit` on every POST even without browser headers. Require matching current or legacy profile on all seven or return 409. Preserve read-only views, guarded copy, edit, restore, launch and owner-bound evidence. Cancellation stays owner-only. |
| [Workers](noko-worker-settings.md) | When enabled use `workers_route` for GET and PUT settings and POST start or stop. Require `workers_authorized` even on GET, including current profile, Origin and live CSRF. Reject legacy headers, Cookie and Authorization. Mutations also need write grant, explicit intent and JSON. Preserve `worker_forbidden`, strict payloads and generation-bound snapshots. |

In `localweb/admission.odin` retain both distinct write gates and `write_path`. Keep browser Origin, CSRF and media precedence. Preserve [bootstrap and probes](noko-local-web-and-health.md), actual bound port, health, fresh overview, auth and reserved paths, local GraphQL fallback and revision-2 unknown API responses. Wrong verbs and aliases follow each existing matcher and shared refusals.

## Framing and lifetime

Settle head-level authority and announced caps before Continue. Count initial and fragmented bytes through fixed and chunked completion. Guard remaining capacity before addition or narrowing. Retain only selected payloads within `API_BODY_MAX` or the smaller `WORKERS_BODY_MAX`. Reject editor GET framing with chunks or positive length and editor surplus including bytes after the final chunk. Else consume only framed bytes. Never dispatch a second request or act on incomplete input.

In `webhost/wire.odin` preserve `chunk_feed` sinks, surplus tracking, probe callers and one status mapping each for 201, 202 and 409. Keep exact lengths, HEAD suppression, hardening and cache policy. Propagate the completion flag through dispatch. Use bounded staged replies and resumable short sends for console and editor with their deadlines. Copy scratch operands before reuse. Borrow instance route bytes only through the retained head. Wipe and release owned body and output buffers with their allocator on every exit.

In `webcli/webcli_darwin.odin` preserve help, probes, diagnostics and exits. Pass independent defaulted grants to one `serve` call. Validate paired store and scope and console source and run bindings. Only `NOKO_WEB_INSTANCE_WRITES=1` with store, definition and separate run root enables writes. Require one explicit profile for `--editor-root` and that mount for `--editor-write`. Distinguish absent worker profile variables from empty or mismatched values. Require an enabled matching profile for write access. Reject invalid configuration before publication.

Keep execution composition in webcli and pure decisions behind public imports. Initialize grants, fresh editor generation, cache and pool before readiness. Require exclusive control for a store or enabled workers. Preserve [live status and reload](noko-environment-live-control.md), exact frames, names-only replies and ownership rechecks. Service control, `editor_advance` and `workers_progress` alongside HTTP. Lost worker authority permanently revokes the pool and joins its threads.

On signals, failure or shutdown stop admission, drain connections without mixing replies, cancel and join owned executions, drain editor jobs and join workers before releasing control. Answer pending control with `Stopping`. Remove only the owned socket and identical publication before releasing the port. Unwind partial setup once. Keep writer context alive through `serve` and close it afterward.

## Acceptance after approval

* Add `#+test` cases in `odin/webhost/combined_actions_test.odin` through real `admit_head` and body processing. With grants together and independently absent, cross execution detail with session cancel, source definition with editable copy, and worker start or stop with instance actions and editor launches. Vary verbs including HEAD, near paths, queries, escapes, Host, profile aliases, Origin, token, intent, media, split frames, cap equality, overflow and surplus. Assert exact selection, status and body, zero unrelated calls or state changes and recovery on the next valid request.
* In `localweb/check.py` register every new name explicitly alongside all 8 localweb, 9 webhost and 6 webcli tests. Keep exact declaration and completion counts, session allocation failures, editor options, publication recovery and targeted cancellation. Preserve every earlier name, assertion and independent negative control.
* Retain warning-free Lean bounds for admission, append, projection, generation, editor sums and worker reservation. Keep all five Quint models, directed and seeded witnesses and independent mutants. Replay decoded inputs through public production transitions and compare all observables from init onward. Native checks cover framing, ownership and I/O beyond those proofs.
* Verification owns the manifest and four source comparisons, all ten independent checks and the original nine serial tasks for bootstrap, console reads, instance actions, editor, worker settings, live environment, workflow instances, instance console and console observation. Preserve dependency and private-access probes, allocation failures, leak checks and real debug and speed CLI runs. Use isolated synthetic local fixtures only, no external traffic, accounts or UI. Keep traces and binaries under `.raven`. Require complete log paths and terminal exit statuses. Missing evidence leaves acceptance open. Neon reviews the whole candidate for correctness, omissions, magic numbers and readability.
