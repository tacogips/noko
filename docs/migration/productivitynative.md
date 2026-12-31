# Saved Google productivity operations

Design for review against 32216eed55127ff31dae32a3c113bf5f681164c0. This addresses
`saved-productivity` in `.riela/gap-after-integration.json`. All implementation and
evidence below are open. Paths under `odin/` refer to this checkout. Historical
paths refer to a5e62e1aa6e2420f1a24de437dcba95ebf516340 before removal.

**Invariant for review.** The selected catalog revision, instance and ordinary
step fix one operation and its operands. Every request, observation, file access
and publication must be within both the explicit rights for that step and the
current local owner's bound account authority. A mutation requires a matching
unused review. At most one physical dispatch can consume it, across processes
and restarts. No ambiguous effect is repeated. A positive case must show the
actual intended effect and the committed result after reopen.

## What the old names mean

The authoritative crosswalk is `crates/services/noko-plugin/src/catalog/data.rs`,
RETAINED and ADDITIONAL. In the table expand R as read and write separately,
B as reader and writer respectively. Prefix the second column with `noko/`
and the executable with `noko-`. A dash means an additional binding with no
retained alias. There are 12 retained spellings, including two for the same
read, and four additional bindings.

| Retained spelling | Official suffix | Package / action | Executable suffix | Destination |
|---|---|---|---|---|
| google-docs-gateway-R | google-docs-R | google-documents / docs-R | google-docs-B | docs |
| google-sheet-gateway-R | google-sheet-R | google-documents / sheet-R | google-sheet-B | sheets |
| google-drive-gateway-R | google-drive-R | google-documents / drive-R | google-drive-B | drive |
| — | google-calendar-R | google-calendar / R | google-calendar-B | calendar |
| gmail-gateway-read, gmail-gateway-reader | gmail-read | gmail / read | gmail-reader | Gmail reads |
| gmail-gateway-draft | gmail-draft | gmail / draft | gmail-draft | draft reads and changes |
| gmail-gateway-sender | gmail-send | gmail / send | gmail-sender | separate send operations |
| gmail-collect | gmail-collect | gmail / collect | gmail-reader | collect and native continuation |
| gmail-digest | gmail-digest | gmail / digest | gmail-reader | local digest |
| — | gmail-threads | gmail / threads | gmail-threads | thirteen mailbox changes |
| — | gmail-message-box | gmail / message-box | gmail-message-box | import and insert |

Keep the digest declaration `kv:read`, `kv:write` in historical resolution and
trust-tier refusals. It grants no access to a native store. The old
`testdata/parity/plugins/gmail/plug-plugin-gmail-actions-digest-82b2121a.toml`
uses a synthetic executable and expects refusal. The reader's GraphQL catalog
doesn't implement collect/digest roots. The durable Odin collection and digest
are the replacement. Likewise a binding alone doesn't demonstrate an authored
workflow. `crates/services/noko-adapter/src/gmail_workflow.rs` specifically
projects gmail/read, optional version "1", config operation `message.get` and
optional version "1" only, no attachments, selecting only input.id, to
`message get --id ID` without stdin. Ignore unrelated legacy input, reject
extra config. Require the exact ok=true/data envelope within 1,000,000 bytes
and project only string id, threadId, snippet under data. Retain this projection
for the saved message_get result, check requested id, enforce the smaller host
limit and never forward arbitrary plugin input.

Use the table for discovery, migration examples and independent comparison.
Resolve by whole package, action and operation, including product and tier.
Keep aliases as lookup metadata only. No execution by name search, new trust
root, forwarding executable, generic plugin permission or Google Service route.
Preserve old plugin reservations and refusal cases. Keep standalone help,
version, diagnostic, sign-in and dry-run outcomes separate from saved effects.
The old Docs and Calendar `auth login|status|refresh|logout` move to shared
`noko google auth` and bound renewal. No environment token, gcloud, service
account, base URL, credential path or browser in a saved plan.

## Integration contract and independent ownership

At this revision `flowplan/native.odin` exposes saved Gmail collect, resume
and draft_create only among these products. Docs, Sheets, Drive, Calendar,
the remaining Gmail reads, draft management, sends and mailbox changes have
direct clients but lack saved dispatch. Ingest lacks even a direct handler.
`pluginregistry/search.odin` is metadata. Neither a search match nor a generic
command launch demonstrates a pinned native effect. For existing replacements
first compare the direct client against the historical fixture, then use the
same builder for the saved result. Keep any mismatch open.

Start with [serviceworkflow](serviceworkflow.md) and its [interface](serviceworkflow-interface.md).
Their service path now exists. Use [implementation order](implementation-order.md)
for compiler ownership, diagnostics and recovery. Keep the generic grant,
stepgrant order, consent and journal semantics, including the nonrepeatable
Plugin encoding, unchanged.

1. **Host owner** owns only shared routing and integration. Append
   `Docs, Sheets, Drive, Calendar, Gmail_Action` in that order to
   `flowplan.Native_Op`. For each S add `S_Record` and `S_View` to the
   respective unions. Extend descriptor forward and reverse lookup,
   `native_service_operation`, exhaustive home/public exclusions,
   `runhost.native_service_view`, `native_config` and the two
   `cmd/noko/service_workflow_darwin.odin` switches. Preserve the nine
   literal descriptors, Google Service, Wrike, Resend and OCR. Keep
   `gmail_operation`, `Gmail_View`, `Native_Gmail_Adapter` and all three
   current Gmail selectors byte-compatible. New Gmail suffixes alone reach
   the service branch. No fallback to a tag-only identity.
2. The same owner extends both `strip_native` scans, request validation,
   `Service_Selectors`, `native_service_selector`, `Service_Grant`,
   `native_service_grant_matches` and `native_service_seal`. Add a distinct
   comparable `S_Grant` per arm. Each carries the concrete operation ID,
   account, apply, confirm and exactly the applicable rights below. Use
   string paths, a closed allowance enum and explicit presence bits. An
   unrelated arm must have no residual rights. Extend exhaustive consumers
   including test switches with positive and negative cases, retaining every
   old assertion. Use a new framed domain per family and version and cover
   every field and presence bit in fixed schema order before the existing
   owner, coordinate, step, source, instance, prior seal and identity suffix.
   Keep all existing seal vectors. Reuse `native_service_only` and
   `native_service_dispatch_valid` even for typed callers bypassing argv.
3. **Five family owners** take one prefix each, `docs`, `sheets`, `drive`,
   `calendar`, `gmail_action` (external family `gmail`). Each owns
   `flowplan/native_P.odin`, `runhost/native_P_grant.odin`,
   `cmd/noko/P_workflow_darwin.odin`, family-specific connector files and
   `tests/productivitynative/P/`. Freeze these contracts before parallel work.
   Each supplies `P_operation(qualified: string) -> spec.ID` (Invalid on
   failure), `schema_P(^Schema,u32) -> bool`, `lower_native_P(^Schema,u32)
   -> Native_Operands`, `native_P_view(^Backing,^Native_Operands) -> Native_View`
   and `P_view_valid(S_View) -> bool`. Store spans and presence in the
   private record, return a plan-borrowed view with version u8, typed ID,
   account and concrete selection. Use pure spec subpackages below the
   connector, with separate product files and one shared office ID table.
   Spec owns closed operation, option, role and effect enums with invalid
   zero values. No transport, credentials, SQL or command imports into
   flowplan. Explicitly translate to direct enums whose zero may be valid.
4. Each family supplies `P_selector(Service_Selectors, operation, account,
   apply, confirm: string) -> (S_Grant,bool)` (first parameter is the
   selector value), `P_matches(^S_Grant,fp.S_View) -> bool`,
   `P_workflow_bind(fp.S_View,^rh.S_Grant,rh.Native_Connector_Preview,fresh:
   bool) -> ([32]u8,bool)` and `P_workflow_run(^rh.Native_Dispatch,[]u8,
   mem.Allocator) -> (int,rh.Native_Result)`. The latter two are synchronous
   cmd procedures. Repeat arm, row, account, operands, rights, binding and
   ticket checks at the worker. Return zero commitment and false on error.
   CLI family handlers implement `P_workflow_help/run_cli([]string) -> (int,bool)`
   as two handlers for `connector_cli_add`. Install once per new family.
   Extend the existing gmail handler by exact suffix before its draft parser,
   preserving `connector gmail send --help` refusal. No worker calls main,
   installs signal handlers, writes stdout or launches a process.
5. **Shared connector owner** takes `googledocs/commands.odin`, shared
   office request/response, file and lease seams, and new private review
   storage. Product owners supply rows in separate files and test them
   against the existing COMMANDS/OPTION_NAMES and registry. Expose to all
   three `googledocs.prepare_saved(spec.Selection, Inputs, allocator) ->
   (Prepared,Status)`, `execute_saved(^Env,^Prepared,^Guard,^strings.Builder)
   -> Outcome`, `prepared_destroy(^Prepared)`. Inputs borrow verified
   bytes. Prepared owns the exact URL, headers excluding authorization,
   body/upload and sink description. Guard requires bound acquisition,
   active/live, deadline, cancellation, pre-effect claim and sink commit.
   Keep `cli_parse`, `run` and direct defaults intact. Calendar and Gmail
   own equivalent hooks inside their existing packages. Reuse private
   builders and typed outcomes, never parse human error text. Keep the
   Google store and HTTPS client in the Darwin composition.
6. **Consumer owner** takes additive operation help, guides and cross-family
   fixtures. Offer `noko connector F --help --operations` and
   `noko connector F OP --help --operation` with role, effect, fields,
   grant and offline example. Keep operator core 181 and service extension
   36, indices, bytes and historical discovery cases unchanged. Check exact
   qualified lookup, collisions, missing handlers, sizing and denial.
   No edits to validation or scheduling tools. Join shared contracts first,
   then individual families, then the independent consumer.

## Saved grammar

Use `noko-plan-2`, one declared native node used once by one ordinary step,
only existing literal/pass/fail scaffolding. Keep `check_native_graph`
restrictions on merged depth, dependencies, params, question/mixed, fanout,
other roles and mixed operations. No hidden second declaration or reuse.
No operand derived from incoming text. Register through `catalog.apply` and
`planhost.open_inputs` using existing definition capabilities. Only checked
catalog launch gets stored native execution. Keep file, plugin and bundle
restrictions.

New native objects contain exactly `op:"F.OP"`, numeric `version:1`,
`account` and `operands` (object, possibly empty). F is docs, sheets, drive,
calendar or gmail. OP is the exact lowercase registry ID in the selected
product below, plus the explicitly named new Gmail rows. Reject duplicates
after decoding, unknown fields, wrong products, empty values, NUL, invalid
UTF-8, substitutions, extra rights, help, dry-run and auth. Preserve source,
token, argument, path and family bounds, using the smaller limit. Validate
shape before IO, body content before lease. Use the family account validator
and unambiguous single @ separator. No default account in saved work.

Operand keys spell the direct long option without `--`, including hyphens.
Values are literal strings, including decimal options, except bare switches
which take only literal true and the expressly typed exceptions below.
Positional keys are named in the family section. Require an adjacent
`inputSha256` for each office input-file, json-file or input (only one source).
All Sha256 values are 64 lowercase hex over exact bytes. Paths are absolute,
canonical and bounded. A path or confirmation in source describes the requested
operation and conveys no right. Keep old flat Gmail schemas unchanged.

| Phase | Proposed invocation |
|---|---|
| Review a remote change | `noko connector F OP --account A --grant OP --plan --snapshot TOKEN --step STEP` plus applicable rights and private input |
| Run | `noko workflow run --store ABS --run-id N --catalog-snapshot TOKEN --authorize-launch --connector-grant F.OP@A` plus rights and, for remote changes only, `--connector-apply ID --connector-confirm DIGEST` |
| Reopen | `noko workflow resume --store ABS --run-id N` plus identical authorization tail starting at `--authorize-launch`, no snapshot |
| Local change status | `noko connector F OP --account A --grant OP --status ID` only, authenticated under the original owner and binding, no provider calls |

Use `with_service_step` for review. Require both selectors once and the
actual step ID. Match current coordinate, revision, instance, op and account
before inspecting credentials or opening input. No operand overrides.
Reads, including POST reads, and local saves take no apply or confirm.
For new rows use the following secondary flags verbatim at review when
applicable and on run and reopen. No aliases, implicit rights, repetitions,
unused flags, mixed service, public, command, model, home or plugin grants.

* `--connector-read-grant PATH` for the one office input. For Drive output
  or Gmail save require `--connector-create-grant PATH` equal to that sink.
  Drive overwrite additionally requires `--connector-overwrite-grant PATH`
  and source overwrite=true. Gmail save is exclusive. Restrict saved
  overwrite to an owner-controlled directory with serialized publication
  and a checked existing regular target. If replacement identity cannot be
  protected refuse it. Direct overwrite remains available.
* `--connector-store-read` for digest only. For a reply or forward require
  `--connector-reader-grant message_get`, for send_draft
  `--connector-reader-grant draft_get`. These permit only the specific
  observation on the same bound login. No arbitrary reader or account.
* `--allow-send` for every send. Mailbox changes require exactly one of
  `--allow-modify`, `--allow-delete`, `--allow-labels` and
  `--connector-target TARGET` matching the direct confirmation below.
  Ingest takes `--allow-import` or `--allow-insert` respectively. No
  implicit permission from a writer scope, source boolean or another action.

## Docs, Sheets and Drive

Historical authority comes from `crates/plugins/google-documents/{cli/src/lib.rs,core/src/catalog.rs}`,
`bins/noko-google-docs-{reader/src/read_handler,writer/src/write_handler}.rs`
and the product/tier mains sharing those handlers. Preserve the six bindings,
26 reads, 30 working changes and the unavailable 31st change. Current
`cmd/noko/googledocs_darwin.odin` reaches `connectors/googledocs` directly.
Use [read §5](noko-gdocs-read.md#5-behaviour) and
[write §5](noko-gdocs-write.md#5-behaviour) for exact methods, field order,
body rules and reviewed differences. Direct form is `noko gdocs GROUP VERB
[--account A] [--dry-run] [--key value|--key=value]...`. In this inventory
each option word denotes that exact long flag. Brackets mean optional.
Use the registry suffix formed by joining group and verb with underscores
and replacing hyphens by underscores, except where explicitly mapped.

**Docs** uses documents.readonly or documents on docs.googleapis.com v1.
`document get` requires document-id, optional include-tabs-content true/false
and suggestions-view-mode (DEFAULT_FOR_CURRENT_ACCESS, SUGGESTIONS_INLINE,
PREVIEW_SUGGESTIONS_ACCEPTED, PREVIEW_WITHOUT_SUGGESTIONS).
`document create` takes exactly one of title, json, json-file.
`document batch-update` → document_update takes document-id and exactly
one of text, json, json-file. Text inserts at endOfSegmentLocation. Keep
the 40-name batch allowlist, unambiguous requests and exact order.

**Sheets** uses spreadsheets.readonly or spreadsheets on sheets.googleapis.com
v4. Every row except create takes spreadsheet-id.

| Group and verb | Additional fields and exceptions |
|---|---|
| spreadsheet get | none |
| spreadsheet get-by-data-filter → spreadsheet_filter | input-file, POST read |
| values get, values batch-get | range, sent as ranges for batch |
| values batch-get-by-data-filter → values_filter | input-file, POST read |
| developer-metadata get → metadata_get, search → metadata_search | metadata-id for get, input-file for POST search |
| spreadsheet create | title |
| spreadsheet batch-update → spreadsheet_update | confirm-spreadsheet-id equal to target, input-file, 69-name batch allowlist |
| sheet copy-to → sheet_copy | sheet-id, destination-spreadsheet-id |
| values append, values update | range, value-input-option, exactly one of input-file, json-values, values, optional major-dimension on arrays only |
| values clear | range, equal confirm-range |
| values batch-update, values batch-update-by-data-filter → values_filter_update for the latter | input-file, value-input-option precisely once between body and option, sent in body |
| values batch-clear, values batch-clear-by-data-filter → values_filter_clear for the latter | input-file and confirm-clear |

Preserve RAW versus USER_ENTERED, ROWS versus COLUMNS, arrays of rows for
values and the direct object rules. Never choose formula evaluation on behalf
of a caller. Distinguish correct POST append, PUT update and destructive clear.

**Drive** uses drive.readonly or drive.file on www.googleapis.com v3.
P means optional page-size, page-token, page-all and max-pages. M means
optional max-bytes, output and overwrite. F means file-id. For each of
permissions, comments, replies, revisions let X be its singular name.

| Group and verb | Fields |
|---|---|
| about get | none |
| changes start-token → changes_start, changes list | optional drive-id on both, P on list with mandatory page-token |
| shared-drives list → drives_list, get → drives_get | list P and optional query, get drive-id |
| files list, get | list P and optional query and drive-id, get F |
| files download, export | F and M, export also mime-type |
| X plural list, get | F and P on list, F and X-id on get, replies also comment-id on both |
| revisions download | F, revision-id and M |
| folders create | name, parent-id |
| files upload | input, name, parent-id, mime-type, optional max-bytes |
| files copy, rename, move, trash, untrash, delete | F and equal confirm-file-id. Copy optional name and parent-id. Rename needs name. Move needs add-parents and/or remove-parents as comma-separated IDs. Delete needs acknowledge-permanent-delete |
| permissions create | F, type, role. Exactly email for user/group, domain for domain, neither for anyone. Domain and anyone require acknowledge-broad-access |
| permissions update, delete | F, permission-id, confirm-permission-id, role on update only |
| comments create, replies create | F, content. Replies also comment-id and optional action resolve/reopen |
| comments/replies update, delete | F, X-id, matching confirm-X-id, content on update, replies also comment-id |
| revisions update | F, revision-id, confirm-revision-id and keep-forever and/or publish |

Require equal target confirmations. Roles are organizer, fileOrganizer,
writer, commenter or reader. Preserve owner refusal. Keep `files replace-content`
(file-id, confirm-file-id, input, max-bytes, expected-modified-time),
expected-modified-time on rename/move/trash/untrash/delete and expected-role
on permissions update/delete unavailable, direct exit 5 and no saved lowering.
Retain fields=* and shared-drive query additions. Page size 1–1000,
max-pages 1–100 only with page-all, default 10. Preserve seeded cursor
cycle checks, complete pages with continuation at limit and 64 MiB aggregate.
No partial pages on failure. IDs up to 1024 bytes, ordinary values 8 KiB,
large content and JSON inputs 8 MiB, 16,384 nodes, media default 8 MiB,
64 MiB cap (reject larger upload option). No overwrite without output.
Preserve exact bytes for authorized files, byte-count receipt, UTF-8 only
without sink, no added media newline. Keep 4 MiB resumable chunks, 256 parts,
three stalls, validated Location on the allowed session hosts, monotone
acknowledged prefix and one final completion. A full-length 308 is ambiguous.

## Calendar

Compare `bins/noko-google-calendar-{reader,writer}/src/main.rs` and
`crates/plugins/google-calendar/{cli,read,write}/src/lib.rs` with
`cmd/noko/calendar_darwin.odin` and [the Calendar contract](noko-calendar.md).
Direct `noko calendar [--account A]` retains these positional forms.

| Direct words | Saved suffix and operands | Effect under www.googleapis.com/calendar/v3/ |
|---|---|---|
| calendars | calendars {} | GET users/me/calendarList |
| events C | events calendar | GET calendars/C/events |
| event C ID | event calendar,id | GET calendars/C/events/ID |
| free-busy JSON | free_busy body | POST freeBusy, reader |
| create C JSON | create calendar,body | POST events |
| update C ID JSON | update calendar,id,body | PATCH one event |
| delete C ID | delete calendar,id | DELETE one event |
| raw-api METHOD PATH ACCESS [JSON] | raw_read, raw_write or raw_delete with method,path,access and optional body | constrained Calendar-relative request only |

Use JSON text for body. Keep `graphql [query] QUERY [JSON]` as the existing
direct projection into the first four typed reads. Demonstrate calendarList
or calendars, events(calendar), event(calendar,id), freeBusy(input or argument
object) against identical saved operands. One root, 65,536 bytes, depth 16,
no inline arguments, aliases, directives or fragments. Selection does not
filter the response. No stored query interpreter. Lists return one page,
including next token. Use the constrained GET for the next page.

Preserve `calendar.raw_plan/raw_url` restrictions. GET with auto/read/write
has no body and stays raw_read, write access requires writer identity.
POST/PUT/PATCH require write and raw_write, DELETE write and raw_delete.
Even a raw POST to freeBusy needs writer review. No absolute URL, origin,
method override, header, percent-encoded path, empty/dot segment, backslash,
fragment or credential query. Keep the query name, escape and visible byte
checks, reject duplicate or disguised credential/override keys in saved
requests. Match exact encoded relative path, query order, access, method
and body in the review and seal. Never convert a typed grant into raw access.

Reuse `calendar.prepare`, Plan, is_change, run and change_next. Separate
deterministic validation from create-time randomness. Generate a Meet
conferenceData.createRequest.requestId UUID v4 once at review and freeze
the sorted compact body, including attendees and notification parameters.
No regeneration on admission, retry or resume. Require object events, encode
each ID as one segment, URL ≤8192 bytes. Preserve offset and nanosecond
checks, positive free/busy interval ≤366 days, 1–50 items with IDs,
groupExpansionMax 1–100, calendarExpansionMax 1–50 and nonempty timeZone
when present. Retain strict JSON depth 128, response member budget 262144,
4 MiB reads, 65536-byte changes, sorted line output and null empty change.
Keep redaction and distinct applied-unread and unknown outcomes (direct
exit 7). Keep the existing retry decisions below.

## Gmail

Historical sources include all five `bins/noko-gmail-*/src/main.rs`,
`crates/plugins/gmail/cli/src/{lib,catalog}.rs`, core mode matrix and
preflight, draft/send GraphQL resolvers, mailbox and ingest implementations.
Reader also has the exact message get shortcut. Shared CLI offered
`doctor`, `config validate PATH`, `graphql schema`, `graphql search TERM`,
`graphql query DOCUMENT [--variables JSON]` and
`graphql query-file PATH [--variables-file PATH]`. File reads capped at
262144 bytes, object variables, syntax before capability before estimated
budget (two per root, maximum 1000), then credentials. Compare offline
diagnosis, configuration refusal, operation discovery and typed argument
projections separately. Retain legacy invalid-input, capability and auth
distinctions. No arbitrary document, file reader or multiple roots in saved
steps. Record any unproved diagnostic or SDK replacement separately.

Read roots were common to the tiers. Sender registered draft and send, Draft
only draft beyond reads, Threads mailbox, MessageBox ingest. Keep separate
grants even where a login supports several operations. Direct
`noko gmail ... [--account A]` now uses `gmailcli.route`, `request_of`,
`write_request_of` and `prepare_mailbox`. Preserve direct account default
google-personal only there. Use `gmail.execute`, `gmailwrite.prepare/execute`
and `mailbox_prepare/mailbox_execute` with bound guards. Operation suffixes
are registry IDs, not GraphQL names.

### Reads and durable results

* `profile`, `labels`, `message get --id M` (message_get), `thread get --id T`
  (thread_get), `attachment get --message M --id I [--save PATH]`
  (attachment_get). Keep minimal thread messages, masks, attachment size
  validation and exact decoded bytes at an exclusive sink. No body expansion.
* `messages list`, `messages search`, `threads list` → messages_list,
  messages_search, threads_list. Optional `--q Q --first N --after TOKEN`
  with q mandatory for search. Keep first a JSON integer in saved Gmail,
  1–100, default 25. Preserve absent q versus provided nonempty q. IDs
  1–128 ASCII alphanumeric, underscore or hyphen, attachment ID up to
  2048 with existing part rules. Text/cursor ≤4096, save path ≤1023,
  metadata 65536, list and family output 1 MiB, attachment 15,000,000,
  envelope 21 MiB. Preserve duplicate-key, depth, echo and projection checks.
* `collect|resume|digest --q Q [--first N]`. Keep the existing flat
  `gmail.collect` and `gmail.resume` definitions and run flags from
  [the Gmail interface](gmail-workflow-interface.md). The latter continues
  the collection in a separate snapshot. Workflow resume reopens a run.
  Retain `gmail.collect`, required_grants, authority_of, profile binding,
  staged detail and text attachment projection, reservation accounting,
  page transaction, unique IDs, cursor history and the original limits
  (100 pages, 1000 references, 4096 requests, 64 MiB aggregate, 2000
  attachments per page). Keep per-invocation pages, durable messages and
  complete. No cursor advance on failed page or rollback of earlier commits.
* New `gmail.digest` takes q and optional first plus the independent store
  right. Use `gmail_collection_namespace` with local owner, account and
  original login under the pinned app descriptor. Share the existing
  noncreating directory, gmail.db and sidecar validation. Pass principal
  google, exact account, query, normalized first, expiring readonly and
  store_read grant to `gmail.execute` with .Digest. Read one committed
  snapshot using store_load and digest_within. No direct user's database
  fallback, create, collection, lease, refresh, profile or network. Distinguish
  absent collection from corruption, empty completed from partial. Return
  direct threads/messages/complete/items and optional attachments in stable
  order. Reopen returns the committed bytes even if a later page arrived.

### Drafts, send and originals

| Historical root | Direct words and flags | Saved suffix |
|---|---|---|
| drafts, draft | drafts list [--q Q] [--first N] [--after T], draft get --id D | drafts_list, draft_get |
| createDraft | draft create --mail FILE [--thread T] | existing draft_create, extended draft_create_mail below |
| updateDraft, deleteDraft | draft update --id D --mail FILE [--thread T], draft delete --id D | draft_update, draft_delete |
| createReplyDraft, createForwardDraft | draft reply or draft forward --message M --mail FILE | draft_reply, draft_forward |
| sendMessage | send message --mail FILE [--thread T] | send_message |
| replyMessage, forwardMessage | send reply or send forward --message M --mail FILE | send_reply, send_forward |
| sendDraft | send draft --id D | send_draft |

Keep the direct draft projection of IDs, labels, snippet and selected headers
in place of arbitrary format/body. All sends need `--allow-send`. Only forwards
take `--as-attachment`. Every direct mail input accepts `-` for stdin and
repeated `--attach PATH` (20 path arguments). For new saved mail rows replace
FILE and paths by `mailSha256` and review-only `--mail -`, with attachments
embedded in the input. No input again at launch. Keep the current flat
`gmail.draft_create` with only account and mailSha256, its 64 KiB
`prepare_reviewed` subset, `send_reviewed` draft target, preview/status,
private format, result and rejection cases intact. Use a distinct
`draft_create_mail` mapped to the draft_create registry row for threaded
or richer MIME, never a fallback on failed draft approval. No bare gmail.send.

Require the checked mail object from [Gmail write §6](noko-gmail-write.md#6-behaviour):
from, nonempty to, optional cc, subject for new mail, text, optional
attachments (filename, contentType, data), inReplyTo and references.
Reject unknown fields including bcc, duplicate keys, invalid addresses,
header injection, unsafe filenames, bad encoding and excess counts. Use
reviewed single-mailbox validation for each recipient. Preserve 500
recipients, 100 attachments, 36 MiB direct input, 25 MiB finished MIME,
5 MiB JSON boundary, 900-byte header pieces, encoded names and line folding.
Use the original thread and references for replies, quoted text without
attachments or explicit RFC822 attachment for forwards. Require the authorized
original GET and matching ID, refuse failed or malformed reads before POST.
Freeze original digest, ordered recipients, headers, subject, body, attachment
digests, thread, exact MIME boundary and encoded bytes. Review must show the
operator the actual destination and content summary privately. Compare
observations again before use. No provider text as instructions.

Draft create/reply/forward POST drafts, update PUT drafts/D, delete DELETE
drafts/D. Send message/reply/forward POST messages/send. Send draft is the
distinct drafts/send operation. Direct execution sends only the draft ID.
A saved approval for recipients cannot safely rely on mutable ID alone.
Require authorized draft content observation, freeze the exact message and
draft/message IDs, recheck for edits, and require a provider operation binding
the reviewed content to that draft at submission. Verify that contract
independently before enabling this arm. A GET followed by an ID-only POST
leaves a race. Keep saved send_draft open if atomic binding cannot be shown.
Do not substitute messages/send plus delete, silently send revised mail or
count the direct path as saved evidence. Other sends use the frozen bytes.
Use `gmailwrite.Permit` with both asked and granted, explicit literal
gmail.send, and the exact sender role. Never infer send from compose,
modify, full-mail, a draft ID or a draft receipt.

### Threads and MessageBox

Use [the mailbox wire table](gmail-mailbox-operations.md#exact-request-and-effect-contract)
and `gmailwrite.MAILBOX_ROWS`. Direct `mailbox OP` takes the allowance and
`--confirm TARGET`. Saved suffix changes hyphens to underscores, operands
omit confirm, and the runtime target repeats the exact ID, ordered comma list
or new label name. Each also needs its own review.

* `--allow-modify` covers modify-message-labels and modify-thread-labels
  with --id, batch-modify-message-labels with --ids, optional --add and
  --remove on these three, plus trash-message, untrash-message, trash-thread,
  untrash-thread with --id. Preserve both delta arrays, distinct disjoint
  sets up to 100 per side and all thread members.
* `--allow-delete` covers delete-message, delete-thread with --id and
  batch-delete-messages with --ids. Keep permanent deletion separate from
  trash. Both batch operations take 1–1000 unique ordered IDs, one call.
* `--allow-labels` covers create-label --label JSON, update-label --id L
  --label JSON and delete-label --id L. Preserve strict object, system
  label and embedded identity checks. Deleting a label retains messages.

The mailbox route exists today. **Import and insert are separate missing
operations.** Add `gmail.import_message` and `gmail.insert_message` with a
dedicated ingest spec, registry and handler. Follow historical
`crates/plugins/gmail/ingest/src/lib.rs` and `core/src/upload.rs`.
Map importMessage/insertMessage to POST messages/import or messages/insert.
Use `rawSha256` over decoded RFC822 bytes, review-only `--raw -` supplying
bounded base64url with optional padding. Original filePath was exclusive
with raw and required a confined reader. The shipped registration supplied
none. Preserve filePath refusal. Optional literal labelIds array of IDs,
threadId, internalDateSource dateHeader|receivedTime, deleted boolean,
import-only neverMarkSpam and processForCalendar booleans. Preserve explicit
false and ordered query fields. Require header separator CRLF CRLF or LF LF,
≤25 MiB decoded, prebound encoded size. Through 5 MiB send sorted JSON with
unpadded raw and metadata. Above it initiate resumable upload with metadata,
type message/rfc822 and length, 256 KiB PUTs with Content-Range to the
validated HTTPS gmail.googleapis.com:443 session only. No userinfo or
fragment. Keep the bounded empty status probe after a lost piece, reject
regression, beyond-sent progress, full 308, early success or exhausted
stalls. Never restart a session after uncertainty. Use the dedicated
Message_Box login and distinct ingest right, never a delete or thread grant.
Preserve returned message identity and checked provider result. Prove any
new direct ingest surface separately from these saved submissions.

## Authority, publication and recovery

**Binding.** Follow `cmd/noko/gmail_workflow_darwin.odin` for private root
ownership and `auth.inspect` before any lease. Compare the local owner, app,
credentials and Google directory device/inode, account, nonzero stable login,
subject policy, exact role scope set and current registry host, effect and
operation. Use `google.scopes_for` in `google/services.odin`. Calendar reader
and writer both include calendarlist.readonly and freebusy alongside their
respective events access. Gmail reader requires readonly, draft (including
draft reads) adds compose, sender adds literal send, Threads uses readonly,
modify and insert, Message_Box uses full mail. Follow the direct mailbox
split for permanent deletes versus modification and label management.
Preserve historical mode names separately from these OAuth bundles. Refuse
empty, duplicate, extra, substituted, expired-unrenewable or replaced identity.
Only an authorized worker or explicitly authorized preview observation may
refresh. Keep authentication commands and scopes out of source.

Frame and commit the identity, exact granted rights, operation version,
preview and authenticated approval commitment. For a read bind resource and
source digests and any authorized input digest and sink parent identity.
Do not include evolving mailbox contents, access token or a mutable output
existence bit in reopen identity. Use fresh=true on Run and every prepare.
Use false only for comparison, publication and authenticated reopen, where
a spent or expired review may identify the run. Never launch under that
mode. Compare the saved policy before recovery, including terminal reopen.
Keep the original snapshot even after head replacement. Never recreate
approval, read stdin or re-resolve the catalog head on resume.

`native_prepare` stores service.binding in Native_Slot.identity. Add a
read-only `service_binding: [32]u8` copy on Native_Dispatch for these arms
so the worker can compare the exact sample from which it takes the login
against that slot. A separate boolean live check followed by unbound
acquisition races a login swap. Pin the first and renewed lease to that
login via `auth.acquire_with_summary` and Google refresh, verifying scopes
under lock. Recheck lease generation, expiry margin and linked roots at
each use. A checked refresh can advance generation under that login.
Use `active` for token/cancel/time under lock and full `live` outside it.
No recursive inspection from bind, blocking IO under slot mutex or late
publication. Check before OAuth, each request, wait, piece, file operation,
commit and output. Propagate the shorter monotonic deadline through
transport, including refresh. Equality expires. Retain Gmail 10-minute
invocation and 30-second read caps, office 30-second JSON reads, 120-second
media/changes and 300-second parts within the host budget. Use only
connectors/transport, fixed Google OAuth and family hosts, verified TLS,
public resolution and zero redirects. No credential on a rejected origin.

**Review and claim.** Reuse the reviewed Gmail intent pattern without
changing its domain, key, body limit or schema. The shared connector owner
provides a new productivity-only authenticated store with distinct family
and purpose domains and typed family validators. Provide `save` of a frozen
plan and bytes, `inspect(id,expected,fresh)` returning a verified commitment,
`consume(id,expected,physical)` returning a unique claim, `finish(claim,
receipt)`, `dispatch_matches`, `status` and `discard_body`. All operate under
a pinned private descriptor with explicit failure. Never deserialize a URL
or request as launch authority. Validate against the typed builder. Use a
random 16-byte ID and authenticated 32-byte confirmation, lowercase hex
32/64 characters, constant-time comparison, issue ≤ now < issue + 300 s,
reject rollback. Show account, role, resource, operation, recipients or
sharing breadth, exact change summary, sizes, digest and expiry on the
private review surface. No effect traffic. Only the named original reads
may contact a provider at review.

Bind the reviewed request method, host, encoded path/query, content type,
ordered body length and digest, generated values, source file and observation
identities to the same subject and preview. Save exact generated bytes
privately. Verify them again before consumption. Claim by exclusive creation,
authenticate and sync file and parent **before** any possible mutation.
Bind policy, preview, run directory device/inode, run ID, step index and ID,
nonzero serial, zero item and wave. Race losers send nothing. Crash or
failure after claim never frees it for reuse. Persist authenticated receipt
against that exact claim before success. Keep outcome, safe copied IDs,
counts and result digest, never tokens, content, signed URLs or raw errors.
Remove spent/expired private payload under ownership, retaining the fence
and evidence. Do not erase another attempt's files.

**Local files.** Check exact rights and owner policy before touching paths.
Walk pinned private root descriptors without following links, reject dot
components, aliases, devices, hard links and unsafe parents. Check opened
identity, size, digest and linkage before and after reading, use those same
bytes for dispatch. Bind review to file and parent identity even across
same-byte replacement. Preserve the direct size ceilings and never reopen
via an unchecked pathname. Validate output parent, exclusivity or authorized
replacement before requesting bytes. Stage privately on the same device,
handle short IO and EINTR, sync, close, revalidate liveness and publish
atomically with no replacement by default. Sync directory and record
publication. Use a durable per-dispatch sink claim before rename. After
possible publication never rewrite on recovery. Failures before publication
remove only owned staging. A failed sync after rename is uncertain.
No arbitrary output path from provider metadata.

**Failures.** Preserve standalone retry behavior and the existing Gmail
draft single POST. Saved mutations have one claim and one logical submission.
Disable generic HTTP retries. Within that dispatch only, retain direct
family-proven safe transitions with identical bytes. Docs and Gmail may
renew once on definitive 401 where their own protocol allows it. Calendar
uses `change_next`, one renewal, at most three bounded waits on transient
not-sent or qualifying 429/rate-only 403, Retry-After ≤60 s, otherwise
500/1000/2000 ms per the existing rule. Never replay a lost request, 5xx
change or unread success. Preserve upload status probes and confirmed offset
continuations within the same pinned session only. Gmail MIME retains its
16-request and three-message-copy limits. A failed Drive start or nonfinal
part with proof the file cannot exist stays distinct from loss at the last
byte. No second finalization, whole-batch retry or inferred rollback.

Report .Refused only for denial before dispatch, .Stopped for proven
nonlaunch cancellation, .Failed for known failure or rejection, .Lost
for possible effect without safe result, and .Ok only with checked complete
publication. Preserve accepted-but-unread, pending, partial, rejected and
unknown separately in family evidence. Acceptance of mail proves no inbox
delivery. If interrupted after submission or before receipt, status is
unknown unless authenticated evidence says more. No rerun, resume, status
or idempotency key automatically repeats a mutation. A family receipt
survives host failure. Never reconstruct a missing host result from it.
Require the original authenticated physical dispatch and committed host
journal to correlate a recovered result. Reject stale serials, corrupt
records or missing authority. Preserve `native_resume_verdict`, both
coordinator publication checks and existing nonlaunch recovery.

Use one complete private text result matching direct bytes where representable
(except the documented message projection and existing collect/draft receipts).
Apply `flowcore.result_valid(.Plugin,0,...)` and 65536-byte limit including
framing. No silent clipping, partial JSON, provider-controlled logs or
ungranted spill. Use explicit media sinks for binary output. Oversize or
empty invalid host results fail, retaining known effect evidence. Keep
inspection free of payload. Exact source export is private and authorized.

**Lifetime.** All callbacks borrow plan, argv, preview, grant, descriptor and
contexts synchronously through physical join. Stop, wake and join workers
and watchdogs before releasing owners. No stack pointers surviving a call.
Keep self-referencing Prepared arenas stationary. Build owners locally,
check every allocation, count, map insertion and narrowing, reserve before
transfer, move once and clear the source. Destroy partial owners by pointer
with original allocator and capacity. Wipe secret, MIME and failed output
scratch, release responses, leases, clients, builders and stores. Check
finalize, rollback, close and sync before returning. No deferred mutation
of results. Preserve the stronger family-specific cleanup rules.

## Offline acceptance plan

These are proposed fixture inputs only. Use fresh private HOME, catalog
fixture descriptors and runs per case. Deny external network. Use synthetic
accounts, clocks and isolated TLS peers at the transport seam with the real
operation builders, production registration, binding, worker and journal.
No live account, browser or desktop. The following is a complete source
example for `read.json` in the private project.

```json
{"format":"noko-plan-2","id":"read-doc","entryStepId":"use","nodes":[{"id":"doc","kind":"native","native":{"op":"docs.document_get","version":1,"account":"dr","operands":{"document-id":"D1"}}}],"steps":[{"id":"use","nodeId":"doc"}],"transitions":[]}
```

Use `noko workflow register read.json`, `noko workflow catalog show read-doc`
and `noko workflow catalog export read-doc`. Compare exact bytes and SHA-256
revision. Take TOKEN from show. Run the grammar above with run ID 11 and
`--connector-grant docs.document_get@dr`. Compare the one GET and complete
result with `noko gdocs document get --account dr --document-id D1`.
Resume in a new process with the same store and authority. Require identical
committed bytes and zero new requests.

For each row below replace the native object and change the definition ID.
Use a separate token and run ID per row. For new rows include version 1 and
the displayed account. Use each OP@account under `--connector-grant`.
For every mutation obtain ID and DIGEST from its own preview first.

| OP@account | Operands or existing flat fields | Additional proof |
|---|---|---|
| sheets.values_update@sw | `{"spreadsheet-id":"S","range":"Tab!A1","value-input-option":"RAW","values":"[[7]]"}` | Review with `noko connector sheets values_update --account sw --grant values_update --plan --snapshot TOKEN --step use`. One PUT, only A1 changes to 7 |
| drive.files_export@vr | `{"file-id":"F","mime-type":"application/pdf","output":"/private/fixture/out.pdf"}` | Substitute actual private fixture path in source and `--connector-create-grant`. Compare exact binary bytes and count, reject existing sink |
| calendar.free_busy@cr | `{"body":"{\"timeMin\":\"2026-01-01T00:00:00Z\",\"timeMax\":\"2026-01-02T00:00:00Z\",\"items\":[{\"id\":\"primary\"}]}"}` | One reader POST, compare busy intervals |
| calendar.update@cw | `{"calendar":"primary","id":"E","body":"{\"summary\":\"Planning\"}"}` | Separate review, one PATCH to E, no other occurrence changed |
| gmail.collect@mr | flat q=in:inbox, first=2, no version | Two pages with duplicate ID yield three unique messages |
| gmail.digest@mr | `{"q":"in:inbox","first":2}` | `--connector-store-read`, zero OAuth/API, compare committed direct projection in the same namespace |
| gmail.send_message@ms | mailSha256 of exact private input | Review with `noko connector gmail send_message --account ms --grant send_message --plan --snapshot TOKEN --step use --allow-send --mail -`. Supply `{"from":"a@example.invalid","to":["b@example.invalid"],"subject":"Test","text":"one"}` with no newline. Repeat --allow-send on run/resume. Decode MIME at peer, exactly one POST messages/send |

### Required independent probes

1. Hand-author the crosswalk and every row above, including all options and
   each historical refusal. Compare actual installed help, register, inspect,
   export, direct fixtures, wire bytes, observed state and reopened result.
   Test every supported row through a real worker, including all 13 mailbox
   operations and both ingest variants. For randomized fields compare the
   frozen value throughout the run. A parser, fake success callback, command
   alias or registry hit alone closes nothing.
2. Change one of account, product, role, grant, scope, snapshot, step,
   version, resource, recipient, body, query, range, target confirmation,
   file inode, parent, owner or login. Exercise malformed duplicate keys,
   wrong union arms, zero values, mixed graphs and terminal missing grants.
   Require no unauthorized file, OAuth, API, claim or output. For changed
   remote observations permit only the authorized GET, zero mutations.
   Deny draft approval for send, sender for delete, reader for raw POST,
   cross-product office writers, same-alias relogin and changed refresh scopes.
3. Exercise Docs tab modes, malformed batches and all batch names, Sheets
   filters, formula mode and clear mismatches, Drive page cycles and limits,
   binary and short writes, link swaps, broad sharing and permanent deletion.
   Probe resumable offset stalls, hostile Location, loss before and after
   final byte. Calendar must preserve DST occurrences, 366-day boundary,
   invalid expansion, one Meet ID across waits, retry exhaustion, denied
   redirects, unread success and lost response.
4. Check original authored read filtering, draft update versus deletion,
   quoted versus attached forwards, recipient and thread substitution,
   corrupt original, concurrent draft edit, MIME thresholds and upload loss.
   Distinguish trash, restore, permanent delete, label membership and ingest.
   Compare batch effects to a seeded mailbox before and after. At collection
   expiry equality, swap mailbox mid-page, fail renewal, restart from last
   commit and compare partial then complete digest. Wrong first, login or
   query cannot see another collection.
5. Race two processes on one approval. Cut before claim, after sync, during
   upload, after provider acceptance, after receipt and before/after journal
   publication. Inject cancellation, expiry, revoked ticket, corrupt evidence,
   allocation failure at every site, short writes, close errors and output
   at limit and one over. Require one winner, no repeat of uncertain work,
   no late output, exact committed reopen, no leaked owner or private canary.
   Include the positive effect count alongside every denial matrix.

Keep all existing gates, input bounds, independent negative controls,
mutation cases and replay obligations. In particular retain connector-base,
google-auth, gdocs-read/write, calendar, gmail-read/write, mail-collection,
`tests/google_docs`, `tests/calendar`, `tests/gmail{,_read,_write}`
including mailbox.py, `tests/catalogparity/gmail_{workflow,collection,draft}.py`
and native consumers, `tests/serviceworkflow`, all existing service-family
drivers, Google Service, catalog, operator, help, step union and recovery
coverage. Preserve `gmail.send` rejection and direct command replacements.
The coordinator owns package/importer, vet, safety, memory, sanitizer,
mutation, operation and final integration checks on the exact implementation
revision. Record final exit status and complete log path per gate. Formal
work remains paused. No checks ran for this source-only design. Synthetic
results cannot establish live OAuth, provider semantics including atomic
draft send, real delivery, installation or release readiness.
