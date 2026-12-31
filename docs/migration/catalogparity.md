# Native catalog parity

Design for independent review against checkout `6fa53e3b89d3620896c122c54fe10cc49efea680`.
Only the four named findings in the local capability scan are in scope. This is a
source comparison. No runtime result, approval or change of ledger status follows.
This revision addresses the service-child and model-pricing findings on
`f5cf270de68b39e43f2531dc17ec6177dabf969c` and awaits independent review.

## Reading the evidence

Use physical lines in capabilities.tsv (C), service.tsv (S and P refer to the
indexed server and plugin journal lines) and replacements.tsv. Historical source
references below come from the local parity reports and migration designs for
`a5e62e1`. The old implementation trees were not independently inspected.
ODIN-MIGRATION.md 539–541 points to README.md here, especially 203–230.
An exclusion can retire a spelling while leaving its replacement journey open.
As reconcile-ledger-inputs.md:72 requires, structural coverage grants no runtime
credit. evidence-reconciliation and evidence-verdict-reconciliation concern
specific repairs and evidence quality. Neither a past task exit nor an inventory
join establishes these journeys. Keep all IDs, bounds, negative controls, proofs,
mutants and independent gates. No evidence found retires any of the four outcomes.

The common rule is that inspection confers zero authority. Parse a closed
operation and all arguments before I/O. Match an independently authorized
principal, operation and immutable subject again at the last effect boundary.
Unsupported, empty and ambiguous bindings refuse. Never infer dispatch from
a name, discovery row, plugin alias, helping text or previous successful call.

Paths below are under `odin/` unless prefixed by `tests/` or referring to
migration documents. New spellings and limits specific to new operations are
proposals. Existing parsers, projections and serialized identities keep their
original behavior.

## service-child

### Requirement and current boundary

service.tsv:57,110, service.md:17–26 and parity-service.md:186–221 retain
S830 as revised at S841–845. Resolve a package and a mutable local parent
sharing one sealed child. P853 WO-5 requires documentation and grant parity.
P1218–23's synthetic coverage leaves invocation open. Preserve the narrower
read-only contract of noko-service-manifest.md. Catalog registration mutations
and plugin installation are separate operations.

`cmd/noko/main.odin` routes service records separately and service tails to
`service_main.odin`. Discover and serve use `servicemanifest/source_load.odin`
and `compile.odin`. The loaded owner holds framed bytes and parallel metadata.
`add_external` marks every external operation External_Handler_Missing.
`decide.odin` select pins revision, row and grants. Recheck must continue
returning External for an exact trusted external match. Keep that result,
the builtin-only theorem, both old discovery formats and all no-start tests
including the sentinel executable in `tests/service_manifest/process_check.py`.
The missing consumer is a separately bound read handler.

### A. One trusted command

Add `cmd/noko/service_child{,_darwin,_other}.odin` and a bounded accessor in
`servicemanifest/source_load.odin` for the exact entry slice and metadata
of a selected row. Return a borrow into Loaded until close_service. Verify
the source/operation indices and framed lengths, never search by basename.
Keep launch and trust policy outside servicemanifest and serviceapi.

* Add exact local `noko service child inspect --root DIR --profile reader --id shared/command/list`
  and `child invoke` with the same selectors plus `--selection HEX --authorize-read`.
  Parse inspect as a possible profile too, then deny it. No requested grant
  overrides. Inspect prints the ID, version, contract pair, both parent keys
  and origin digests, child origin, entry SHA-256, catalog revision, required
  scopes, binding availability and selection. No paths, argv values or bytes.
  No GraphQL invocation. All unrelated external rows remain declaration only.
* Bind only a shipped Darwin list handler. Require both root edges to the
  same pinned package, command list, `bin/list`, `list_request` to
  `list_result`, scopes exactly read, fixed argv exactly `--fixed`, timeout
  120 seconds and a single repeatable valueless verbose descriptor. This
  invocation supplies zero optional flags and empty stdin. Reject any other
  binding, including the historic fixture's extra token argument. The trusted
  executable lists its own packaged operation IDs, taking no ambient inputs.
  Its sole result is a strict JSON object with `items`, at most 64 distinct
  sorted operation names of 1–64 safe ASCII name bytes each. Require a full
  valid object and successful exit. No executable fetched or built on demand.
* Independently provision the approved native helper SHA-256 in the owner's
  private application directory as `service/list.sha256` (64 lowercase hex
  and LF, single-link owner-only regular file, no symlink traversal). Require
  a trusted distribution digest verified by the owner independently of DIR.
  Never create this file from inspection, an editable index, a caller flag
  or a pin in DIR. Absence disables the handler. Limit it to the reviewed
  self-contained read helper above. Document provisioning, withdrawal by
  removal and replacement under the same owner lock as final launch admission.
  Reject overlap of private policy/staging with the authoring root. Keep
  native helper source with the handler under `cmd/noko-service-list/` and
  document separate building and digest verification for installation.
* Require Discover and Read from the current launcher ceiling plus explicit
  local authorization for invoke. Check loss first, even if the graph is now
  unreadable. Compile with service_serve_load and SERVICE_RESERVED. Preserve
  private handle checks, 1024-byte root, 64 KiB documents, 32 sources, 64
  edges, depth 8, 128 operations, lists of 64, 512-byte argv elements and
  4 MiB total. Reject conflicts, aliases, missing contracts and pin mismatch.
  Use sm.select and a domain-separated length-framed SHA-256 over its commitment,
  profile, root directory device/inode, both parent keys, binding version,
  approved digest and entry digest. A selection is only a comparison value.
* At invoke rebuild from fresh material, compare the full selection and
  require exactly the expected External decision for this row, then apply
  the separate binding checks. Never reinterpret External as Eligible.
  Missing or changed selected bytes, pins, contract, parent edges or identity
  give stale_selection. Grant or policy withdrawal gives denied. Unbound
  rows and unsupported platforms give unavailable. Keep malformed initial
  source, budget, memory and I/O failures distinct. No fallback or auto-repin.
* Stage only verified bytes in a unique private directory using the checked
  private-copy and identity-checked discard pattern in
  `pluginexec/local/ops_darwin.odin:526–578`. Never route to plugin_action,
  inherit its streaming environment or reopen the source for exec. Require
  native format, no shell or interpreter. Close all writable handles and
  keep the private directory and copy pinned until the supervised run ends.
  Under owner lock recheck live policy, ceiling, staged name against open
  identity and digest, cancellation and deadline through the spawn below.
  Release lock before waiting. Drain with a combined 64 KiB cap and
  120 s absolute maximum. On stop, overflow or timeout terminate and reap.
  Close pipes and discard only the owned copy on every exit. Suppress stderr.
  A lost wait or result after start is unknown, never a reason to start again.
  Surface cleanup failure. Publish one checked JSON receipt with inspection
  origins, selection, handler version, result and result digest. The caller
  can retain this receipt across restart. No new execution journal.

#### Darwin launch boundary

`commandrun/guard_darwin.odin:spawn,supervise` supplies the process-group,
stop and reap pattern only. Its exec_child calls execve directly.
`pluginrun/guard_darwin.odin:confine_and_run` shows the separation of
guard and Seatbelt, but its sandbox.prepare uses `sandbox/profile.odin`
whose HEAD allows fork, unrestricted exec and global metadata reads.
Keep both general policies and their consumers unchanged.

* `cmd/noko/service_child_darwin.odin` owns a private, mandatory profile
  renderer and launch routine for this binding alone. Take only the admitted
  copy and pinned directory from the host. Start with `(version 1)` and
  `(deny default)`. Allow `process-exec` only with a `literal` matching the
  unique canonical absolute copy path. Allow `file-read*` and
  `file-map-executable` only for that literal and a fixed list of required
  system runtime files under `/usr/lib` and `/System/Library`. Use literal
  paths for those files too. Restrict any path traversal metadata
  to literal ancestors. Deny `process-fork`, `network*` and `file-write*`
  throughout. No Mach service lookup, general exec, directory listing,
  other user file, manifest, credential or policy grant. No imported HEAD
  or caller rules. Validate paths and escape backslash and quote as in
  `sandbox/profile.odin:literal_ok,put_literal`. Reject controls, NUL,
  truncation and allocation failure. A literal exec rule restricts the
  image but cannot count executions. The shipped helper must never
  re-exec itself. Fork denial prevents a second process.
* Follow `sandbox/admit_darwin.odin:build_command` for the fixed argv
  `/usr/bin/sandbox-exec -p PROFILE ABSOLUTE_COPY --fixed` and
  `sandbox/run_darwin.odin:spawn` for posix_spawn, a fresh process group,
  reset signals, fchdir to the pinned private directory and close-on-exec
  by default. Supply an empty envp, EOF on stdin and separate bounded
  stdout and stderr pipes. As in commandrun, have the supervisor poll
  a separate owner pipe alongside both streams. Stop the group on EOF
  or cancellation and retain supervision through termination and wait.
  Keep final admission and spawn together in the supervisor. No caller
  may supply a raw profile, executable path or general spawn request.
  Keep the directory exclusive to this invocation across the wrapper's
  handoff to the helper. Never invoke the copy directly. Missing backend,
  invalid profile, failed setup, policy installation or exec prevents
  helper entry. Wrapper spawn alone establishes neither entry nor success.
  Require a clean wait and the checked helper result. Preserve uncertainty
  on loss after possible entry. No retry or less restrictive path.

**shared_child_launch** in `tests/catalogparity/service_child.py` should use
real compiled variants with equal length and distinguishable valid item lists,
independent host approval and start observations at spawn. Exercise both
parents and one shared registration. Cut after inspection and again after
copy. Require stale and zero starts or the original approved result only.
Revoke with concurrent drift and require denial first. Updating package pins
alone cannot approve new bytes. Explicitly update child and transitive parent
pins, replace trusted digest, restart, inspect anew and invoke once. Compare
both changed ancestors, exact child bytes, receipt origin and unchanged
unrelated rows. Exercise mismatched argv, alias, version, contracts, links,
sandbox denial, cancellation, oversized or malformed output, crash and
cleanup faults. Assert no starts for every unbound or denied selection.

In a private HOME use separately digest-pinned native probes with the same
fixed argv. Bind the listener first and compile its port and synthetic
paths into the probe. Count entry at the first byte of its JSON output
in the capture test, separately from wrapper spawn. In the CLI
case return sorted safe item names reporting each syscall outcome. Require
denial of fork, spawning another copy (use a terminate-only argument
for the attempted descendant), exec of a different system image,
reading an otherwise readable synthetic sibling, creating a file in the
private cwd and connecting to a listening ephemeral IPv4 loopback peer
(`tests/sandbox_run/check.py:network`). Check the denial errors, unchanged
files, zero accepted connections and no surviving process. Establish that
the fixtures work independently. Require a normal confined positive result.
In host tests inject backend spawn failure and submit a malformed profile
to the real wrapper via the private test harness. Require zero helper
entries, no receipt and complete cleanup. Keep fault injection out of
argv and the environment. A crash or timeout cannot prove confinement.

## connector-discovery

### Requirement and current boundary

C45 and C943 retire gateway list and the D25 gateway spelling. Their
replacements.tsv:35,267 join to replacements.md:53 keeps discovery.
connectors.md:18 and parity-integrations.md:98 I01 require grant and
availability parity. Handover 2026-12-26:148 leaves marketing later.
Show that deferral explicitly without claiming support. Preserve the old
two-document contract of `servicemanifest/compile.odin:add_builtin` and
`tests/service_manifest/check.py`. The separate registry family_web.odin
has nine rows. Actual Web routing is main → web_model_{darwin,other} →
connectors/web, including rest.odin, strategy.odin and model.odin.
Local connector list/inspect/resolve/invoke also covers PDF info and has
its own activation checks. No existing service read compares these sets.

### B. Explicit effects comparison

Add `noko service effects --profile inspect|reader [--scope S ...] [--id ID]`
and `noko service serve --once --root DIR --profile PROFILE --effects`.
Only the latter mounts the single read root
`connectorEffects(scopes: [ServiceScope!], id: String)` instead of
serviceManifest. Keep normal serve parsing and schema exact when absent.
Share a typed projection in `servicemanifest/effects.odin` over host-supplied
values. Build the inputs in `cmd/noko/service_effects.odin` from catalog
count/at and resolve, registry.find, operator lookup and actual CLI route
tables. Use `serviceapi/effects.odin` for schema, selection and JSON.
Reuse serve authentication and admission. Do not add HTTP, auth store or
execution imports to the pure owner. Compare installed host capabilities
by operation type only. Never open an installation to decide activation.

* Require channel Discover. Apply profile_ceiling and request_from_names,
  refuse duplicates, unknown scopes and widening. Omission uses the ceiling.
  A narrowed set lacking Discover returns no rows. Inspect with Discover
  sees public static Web descriptions and deferred family status. Document
  and private host rows require Read too. Explicit hidden ID is denied,
  absent ID unknown. Reader may inspect the conditions of a write but
  cannot authorize one. Never map Read to public_web, directory access,
  OAuth, model input or a mutation. Do not accept effect names as scopes.
* Emit stable bytewise ID order and unique versioned descriptors with
  CLI form, input/result type, effect, required grants, local persistence,
  platform, limits, route support, availability reason and separate
  service invocation flag (false throughout). Use exact document IDs,
  `noko.pdf.info` and `web.<registry id>`. Use child forms for multiple CLI
  operations per row. Identify missing route, unsupported platform,
  separate approval required, activation required and CLI-only explicitly.
  A registry mismatch or duplicate fails the entire comparison. A missing
  handler never reports supported. List deferred marketing separately as
  unavailable with no operation or grant. Never leak private registrations.
* Detect and convert require Read_Private_Directory, --authorize-read,
  private absolute directory and 1–10 distinct leaves on Darwin. Project
  catalog request, Classification or Markdown and exact default and ceiling
  limits. Preserve distinct local host activation, store ID, release pin,
  generation, file digest, cap and expiry for both and PDF info. A service
  executable descriptor is eligibility under its own contract only.
* Project fetch and feed as public_web reads of public URLs with no
  credentials, typed page/feed results and their own redirect and parser
  limits (4096 URL bytes, 8,000,000 response bytes, 200,000 characters).
  Collect is public_web plus private checkpoint writes. Show read and stop
  separately as local inspection and stop recording for the exact source/key.
  Never present stop as a GET. Keep the directory URL and key grammar.
* rest_get is GET only. rest_write covers POST, PUT, PATCH and rest_delete
  DELETE. The latter two require web_mutate, exact --approve-mutation
  and the one-use method, canonical URL, body hash and unexpired approval.
  Preserve no redirects, 65,536 body bytes, 8,000,000 response bytes and
  120 s maximum. strategy_read covers show (local) and apply (fresh public
  read). Learn and update also need strategy_save, web_strategy_local and
  creation or matching revision. Model variants additionally need
  strategy_model, web_model_input, both model flags, exact one-use approval
  and a configured host. Report send separately from saving. Derive remaining
  bounds and platform predicates from the typed parsers. No arbitrary method.
* Keep one IPv4 loopback request, fresh stdin bearer, exact Host/Origin,
  five seconds, JSON POST, one root, no aliases, fragments, directives,
  override fields or mutations. Preserve serviceapi's 16 KiB body, 8192
  document bytes, depth 7, 64 selections, 128 rows and 256 KiB output.
  Refuse excess without partial data. Hold the schema at one address until
  disconnect and destroy channel, token, buffers and snapshot on every exit.

**discover_effects** in `tests/catalogparity/effects.py` compares an
independent operation-by-operation matrix against root and family help,
actual parsers and fixture dispatch, local host list and both new surfaces.
Check projections, variables, exact ID, ordering, narrowing, hidden rows,
widening, missing handlers, mixed roots, bad bearer and bounds. Count zero
DNS, credential reads, document opens, worker starts, approval consumption
and writes during comparison. Keep original CLI bytes and GraphQL goldens,
external refusal and all 22 Google Service lookups unchanged.

## gmail-workflow

### Requirement and current boundary

C113, C450 and C1185 are replacements. connectors.md:18,22,43 retains
CLI through workflow to result and a separately authorized draft.
noko-mail-collection.md:18 explicitly leaves workflow exposure open and
records the absence of historical ingest code. Use the message and page
contracts there, parity-integrations.md:126–133's Rust
`crates/plugins/gmail/core/tests/support/api_contract.rs:155–181` and
`draft/tests/http_contract.rs:97ff`, and native collection decisions.
Do not restore gateway, in-process add-on ABI or infer mailbox rights
from pluginregistry. reconcile-round-seven.md:147–154 and
gmail-mailbox-operations.md supersede I02–I05 for direct mailbox routing.
Keep those 13 operations and their tests separate.

Today main → `cmd/noko/gmail_darwin.odin` → `connectors/gmailcli` joins
Google leases to gmail and gmailwrite. family_gmail and family_gmail_write
describe collect/resume/digest and draft_create. In contrast,
`flowplan/native.odin` accepts Public, Home and Google Service.
`runhost/native_grant.odin` recognizes only google-service connector selectors.
`cmd/noko/public_workflow_darwin.odin` installs the Google_Service_Boundary
and `connector_workflow_darwin.odin` requires Google_Service_View. The
Google Service implementation supersedes the earlier missing-route baseline
in google-service.md. Its project and resource contracts cannot authorize mail.

### C. Stored admission and dispatch

Add three version-1 native operations in `flowplan/native_gmail.odin`.
Append stable tags, typed views and lowered records to native.odin. Use
existing schema tape, checked offsets and plan ownership. Compile, export,
reopen and validate the same bytes. No provider, secret, transport or SQLite
imports in flowplan. Accept exactly these native objects in noko-plan-2.

```json
{"op":"gmail.collect","account":"reader","q":"in:inbox","first":2}
{"op":"gmail.resume","account":"reader","q":"in:inbox","first":2}
{"op":"gmail.draft_create","account":"drafter","mailSha256":"<64 lowercase hex digits>"}
```

Require explicit valid Google account name, no default or @ separator.
For collect/resume require gmail.valid_text semantics for q (1–4096 UTF-8
bytes without controls), first optional integer 1–100 default 25.
Reject unknown, repeated or irrelevant fields, raw requests, cursors,
credentials, file paths and send options. Keep graph depth one, unique
ordinary steps, no fanout, dependencies, parameters, question or mixed
mode. Count Gmail with Google Service in check_native_graph's single
connector slot, excluding every other native node. Keep the existing
literal/pass/fail companions and nonrepeatable Plugin journal encoding
with zero installed plugins (public-workflow.md:47–59).

1. Register, inspect and export with workflow register and workflow catalog
   show/export. Run `noko workflow run --store ROOT --run-id N --catalog-snapshot TOKEN --authorize-launch --connector-grant gmail.collect@reader`.
   Resume the same run with `workflow resume --store ROOT --run-id N`
   and exactly the original authorization tail. Match launch grant to the
   precise op and account of the stored step. Use gmail.resume@reader for
   a separately registered continuation step and gmail.draft_create@drafter
   plus --connector-apply ID --connector-confirm DIGEST for creation only.
   Refuse absent, duplicate, extra, crossed, legacy, remote, file-run or
   mixed selectors before credential access. No apply/confirm on reads.
2. In `runhost/native_grant.odin` add a disjoint Gmail discriminator to
   Native_Grant. In native_public_grant.odin require exactly one matching
   branch and reject unused rights in all other branches. Extend
   native_connector.odin preview and native_host_darwin.odin ticket binding.
   Keep the old Google adapter and approval callback typed and unchanged.
   Add sibling Gmail callbacks to the installed composite adapter in
   `cmd/noko/public_workflow_darwin.odin` and implement them in
   `gmail_workflow_darwin.odin`. Match both op and view at accepts,
   identity, approval and run. Reject missing adapter. Keep existing public,
   Home and Google seals byte-identical. Audit exhaustive Native_View switches
   including planhost, flowplan/local and runhost on every target.
3. Seal a length-framed Gmail domain, version, operation, account, normalized
   operands, exact rights, stable login ID, scope set, private store identity,
   approval ID and confirmation when present with the existing legacy
   seal, owner, snapshot, source revision, instance and policy. Inspect
   nonsecret auth summary only after structural and local grant checks.
   Bind the login on the **first** lease too. Check current token generation
   at lease use. Rotation under the same login and unchanged rights can
   replace the credential generation through auth's checked refresh only.
   Never pin a bearer or confuse refresh generation with login identity.
   Refuse replacement, logout, drift or expiry. Recheck inside credential
   policy under lock, avoiding recursive store locking from live callbacks.
4. Keep writer validation, consumed start, device/inode, run, step, ticket,
   job token, stop-only refusal and physical join. Wire live and cancellation
   down through lease, refresh, request send guard, page commit and output.
   Check deadline before each effect, use the lesser of remaining workflow
   time and the host's 10 minute invocation and 30 second read limits.
   Reopen only saved bytes and verify the same seal. A different head never
   changes a running snapshot. No new dispatch for committed or uncertain
   starts, even on resume. Return only validated bounded JSON fitting
   flowrun.result_limit(.Plugin, 0), currently 65,536 bytes.

### D. Collection and continuation

Use `connectors/gmail/{gmail,collection,project,run_darwin,store_darwin}.odin`
and the lease logic of `gmailcli/gmailcli.odin`. Keep read execution free
of gmailwrite imports. Put any shared session glue below gmailcli in a
read-only adapter if needed to exclude write dependencies. Never invoke
a CLI process. Select registry gmail.collect or gmail.resume, exact
gmail:reader with literal https://www.googleapis.com/auth/gmail.readonly
only. Use required_grants and authority_of under principal google. The
selected op covers private store write and profile binding, Messages_List
covers pages and Message_Get details and planned text downloads. No
standalone profile, attachment, digest, draft, send or mailbox mutation.
Require explicit selection of the operation including its stated local
checkpoint effect. Do not copy the direct CLI's unlimited synthetic expiry
into workflow authority.

Use a private workflow collection namespace under the app root scoped by
owner and a length-framed hash of account and stable login. Keep the existing
gmail.db v1 collection_key (principal, account, messages, q, first) within
it. No caller path. Collect creates once, resume requires that exact existing
key and never creates a missing database or resets a scan. Refuse a second
collect. Check for an existing continuation key before refresh. A changed login
cannot adopt prior progress. Keep the mailbox
address binding, reprove via profile after renewal before accepting data,
discard a page served across identities. Match direct GET masks and encoded
queries under gmail.googleapis.com/gmail/v1/users/me/. Only an authorized
OAuth exchange may POST during collection. Check EXPIRY_MARGIN equality,
one bounded refresh on rejection and failure of repeated rejection.

Retain 100 pages, 1000 references including overlaps, 4096 requests,
64 MiB total responses, depth 32, 1 MiB list, 65,536 metadata bytes,
21 MiB attachment envelope, 15,000,000 decoded bytes, all part limits
and durable reservations. Charge outstanding reservations on recovery.
Stage a full page and atomically compare generation and cursor, deduplicate
IDs, preserve first projections and distinct messages sharing a thread,
advance history and head together. Refuse cycles, corrupt budgets, stale
writers and partial pages. Reconcile ambiguous commits by reopening before
continuation. Return completed page count for this invocation, unique
message count and complete as in run_collect. No snippets in run reports.

Distinguish workflow resume from mailbox resume. A cut before start or
after receipt uses normal workflow resume with the identical grant.
After a failed refresh or an uncertain started job, retain the original
failure or uncertainty. Reopen the run to inspect its receipt without
reissuing the ticket. Explicitly launch the saved gmail.resume step in
a fresh run with its own matching grant and the same collection key.
Only uncommitted reads may recur. A completed collection needs no mailbox
GET or refresh. Verify its local head before acquiring a usable bearer.

### E. Separately reviewed draft

Register exact family `gmail` in `cmd/noko/connector_routes_darwin.odin`
via connector_cli_add with handlers in `connector_gmail_darwin.odin`.
Own help, malformed tails and refusals once matched. Keep the earlier
family help pass, Google Service registration, local connectorhost fallback
and direct `noko gmail` parser intact. The only new family verbs are

```text
noko connector gmail draft_create --account A --grant draft_create --plan --snapshot TOKEN --step STEP --mail -
noko connector gmail draft_create --account A --grant draft_create --status ID
```

Resolve the exact pinned step via the existing connector_workflow_plan
snapshot/preview pattern. Read a single bounded JSON mail object from stdin
(up to 64 KiB) matching mailSha256. Require exactly from, to, subject and
text. Use existing mail and MIME validators. Require a valid sender, one
recipient in the to array and nonempty subject and text. No paths, attachments, replies, threads, upload session
or send. Prepare from bytes in gmailwrite, freeze the exact JSON request
including encoded MIME once. Cap it at 256 KiB and below MAX_JSON_MIME.
Never place mail in workflow source, launch arguments, logs or run receipts.

Require registry gmail-write.draft_create and Google gmail:draft with the
literal gmail.readonly and gmail.compose scopes only under the standard
Google auth prefix. No sender, modify, full-mail substitution or
--allow-send. Keep Permit empty. Planning reads the binding without a
lease or provider request. Return account, operation, step, mail hash,
request digest, expiry, random ID and confirmation for review against
the operator's supplied message. Reuse Google's preview, consumption and
receipt contract in `connectors/googleservice/intent`. Factor only the
provider-independent authenticated storage and one-use primitives if
necessary. Keep the Google spec.ID decoder closed. Use distinct Gmail
domain, private directory and key, 16-byte ID and 32-byte confirmation
in lowercase hex, authenticated frozen request, login, scope, preview
and target. Bind issued <= now < issued + 300 seconds with checked math.
Store the prepared body owner-only. After durable consumption keep only
the worker copy, authenticated digest and status. On reopening an expired
plan discard the body without dispatch. Verify integrity
before use. No implicit cleanup of another owner's files.

Apply on the authorized workflow ticket only. Recheck the approved tuple,
lease and live authority. Bind consumption to physical run and ticket as
in intent/workflow.odin. Only a durable exclusive marker winner can issue
one POST to /gmail/v1/users/me/drafts. Add a single-attempt path to
gmailwrite/run_darwin.odin at mutate, bypassing its second attempt for
this operation only. No redirect, credential retry after dispatch or
alternate endpoint. Check the deadline through transport. Validate the
draft ID and projected receipt, persist before success and return only
the safe ID and status. A definite rejection remains rejected. Lost reply,
5xx, malformed success, interrupted delivery, uncertain marker or lost
receipt stays outcome_unknown unless a durable matching receipt resolves
it. Map uncertain dispatch to Lost. Never resend on resume or status.
Status reads authenticated local evidence for this exact account and ID
even after expiry. A marker alone cannot establish delivery or non-delivery. Preserve direct
draft, reply-failure and send behavior.

**Offline acceptance** in `tests/catalogparity/gmail_workflow.py` and an
external Odin consumer should extend `tests/gmail_read/check.py:544–581`,
`tests/gmail_write/check.py:draft_create,lost_answer` and
`tests/google_service/workflow/native_test.odin`. Register and export real
plans. Cut before start, after page one, at refresh, and after receipt
before a following literal. Change the head and restart. Script pages
[m1,m2], [m2,m3], failed renewal then successful rebind. Compare profile,
token and GET order, durable reservation totals, first page after failure,
second page only on continuation, three unique projections and no repeated
completed work. Try wrong login under the same alias, revoked grant,
expiry equality, scope swap, different q/first, corrupt ledger, race,
cancellation and mailbox switch mid-page. Require zero mailbox effects
on local denial and no further effects after detected drift. Race two
draft applies, cross Google and mail approvals, tamper with bytes, expire,
interrupt before and after POST and lose stdout. Check one exact MIME
draft in success, zero sends always, zero POST on denial and no second
creation on unknown. Retain direct digest, mailbox, Google Service,
Home, public workflow and local connector regression controls.

## model-pricing

### Requirement and current boundary

C596's historical ported label covers both catalog and pricing.
service.tsv:104 P722, service.md:100–107 and parity-service.md:470
PS-A1 require pricing_lookup separately from generation, transcription
and decision. P721's loopback exercise predates Odin. replacements.md:42
retains provider cost metadata in the Miko journey. The 2026-12-24
decision in noko-model-discovery.md:3–12,52–62,94–114 supersedes fixed
model defaults and gives Noko the explicit catalog fetch. Keep that source
for the exact route/model passed to Miko. No new provider or turn protocol.
reconcile-round-seven.md:155–166 and reconcile-typed-visibility.md:164–172
concern configured decisions and transport. Neither those decisions nor
post-turn usage settlement supplies a preselection rate.

`cmd/noko/model_cli_darwin.odin:model_main` handles refresh and default
before local list/show. List loads a provider List snapshot and modelconfig,
then modelcatalog merges by backend and ID, losing instance provenance.
`graphql_model_catalog_darwin.odin` projects choices. The keyless OpenRouter
source in `modelfetch/sources.odin` already uses GET /api/v1/models.
decode.odin:finish returns names and declared default. The pricing object
in modelfetch_test.odin:42 is intentionally ignored. Preserve that test,
name deduplication, strict config format, fallback defaults and all offline
list/show, GraphQL and web responses. No source here verifies every
upstream price unit. Treat the mapping below as a proposed source contract
to corroborate with a recorded source schema before enabling production.

### F. One explicit quote

Add the exact suboperation below to `cmd/noko/model_refresh_darwin.odin`
before ordinary refresh parsing. Put its parser and coordinator in
`model_pricing_darwin.odin`. This keeps network access behind refresh.
It reads a quote only. It never commits a listing or default.

```text
noko model refresh pricing --route openrouter --source openrouter-models-api --provider P --model M --grant-provider P --grant-model M --profile-dir ROOT --profile NAME [--actor ACTOR] [--test-loopback PORT]
```

Keep the requested API and the provenance of the observation separate.
As in `model_refresh_parse`, require a single canonical decimal port in
1–65535 if supplied (no sign or leading zero, at most five digits).
Reuse the file-private digits_value through a package-private parser
helper. Reject duplicate flags and explicit `--source test-loopback`.
The required source always selects the keyless OpenRouter API, path and
decoder. Only the parsed port option selects the fixture transport.

| Explicit option | Only permitted base | Required OpenRouter listing source and emitted quote source |
| --- | --- | --- |
| absent | `https://openrouter.ai` | `openrouter-models-api` |
| `--test-loopback PORT` | `http://127.0.0.1:PORT` | `test-loopback` |

This follows `modelfetch/https.odin:fetch,loopback_base` and
`noko-model-discovery.md:94–106`. Ordinary refresh resolves the API first
and stamps a successful local listing with .Test_Loopback. Keep that
format. It records neither a port nor a peer identity. Pin the explicit
port for this quote only. Never infer a port or mode from config,
environment, provider endpoint or transport failure. A fixture quote
cannot serve as production pricing evidence.

* Require the complete pair of grants equal byte for byte, valid instance
  ID up to 64 bytes and valid open model ID up to 256 bytes. Reject extra
  flags, URLs, keys, credential descriptors, launch rights and overrides.
  Use provider_resolve and provider_apply with the same owner/actor List
  authority as list. No anonymous fallback or provider mutation. In
  `modelcatalog/pricing.odin` resolve exactly one configured registration
  by instance ID in that snapshot, driver OpenRouter, reject failed or
  unavailable observations. Require that instance's custom or configured
  default model and its exact membership in the configured OpenRouter
  source list. Recheck the merged catalog row for the same backend and ID.
  A row from another registration, an arbitrary alias, a default alone,
  a label or a cross-driver name cannot substitute. Ordinary custom
  selection remains supported independently of quote availability.
* Pin profile and actor, provider revision and instance, driver, model,
  config revision, route, requested API, mode, port, stored source,
  listed-at and membership before fetch. Check modelconfig.source_allowed
  for both the requested API and stored source, then require exact equality
  of the latter to the table entry for this mode. Both tokens are legal
  for this route, so source_allowed alone cannot establish that equality.
  Require positive nonfuture listed-at. On missing or mismatched source
  refuse before dialing and request explicit ordinary refresh in that mode.
  Repeat admission at send and before publishing under the same owner.
  Compare the full tuple and current rights. Reject changed revision,
  disappearance or clock rollback as stale. Never silently switch sources.
* In `modelfetch/{https,pricing,scan}.odin` reuse the existing bounded
  transport and scanner, branch into a quote decoder before losing price
  fields. Resolve endpoint_of(.OpenRouter_Api) from `modelfetch/sources.odin`.
  Issue exactly one keyless GET to `/api/v1/models` on the selected base.
  Production requires HTTPS with full TLS checks. Only the explicit fixture
  branch constructs loopback_base and enables allow_plain for that numeric
  address. Reject nonempty credentials in both branches before dial.
  No fixture token, authorization, cookies, provider secret, query, request
  body, proxy, redirects, retry or child. Keep status 200, application/json,
  identity encoding,
  10/20/10/60 second connect/head/idle/total maxima, 4 MiB success,
  64 KiB error, depth 32 and 1024 models. Reject partial pages including
  has_more or non-null links.next, duplicate decoded keys or model IDs,
  malformed UTF-8, truncation and trailing values. Scan to the end even
  after the first hit. Bound all temporary keys and decoded objects by
  the body and checked allocation budget. Extra unrelated fields use
  the existing bounded skip. Missing selected model is unavailable.
* Return a single bounded JSON object (4096 bytes maximum) containing
  instance, driver, route, source, exact model, provider and config
  revisions, observed Unix seconds, response SHA-256 and separate input
  and output rate records. For the selected data item map pricing.prompt
  to USD per input token and pricing.completion to USD per output token.
  Never infer units from magnitudes or convert per million. Reject conflicting
  currency or denominator metadata. Absent pricing or a missing member
  means unknown for that direction, with no amount. Explicit decimal zero
  means known zero. A null, wrong type or invalid supplied rate refuses the
  quote. Accept only decimal strings matching
  `(0|[1-9][0-9]{0,17})([.][0-9]{1,18})?`. Preserve exact digits including
  trailing zeroes. No floats, exponent, sign, whitespace, summing or
  rounding. Keep other cost dimensions outside this quote. Unknown never
  implies free usage or invalidates quota.
* Quotes describe this observation alone. No cache, fallback to a previous
  price or implicit authorization for later launch. Require monotonic
  elapsed time strictly below the total deadline through publication.
  Reject stale HTTP evidence (nonzero Age, expired Expires, invalid or
  conflicting freshness metadata) and request revalidation. Distinguish
  unpriced success from stale, denied, unsupported source, transport,
  malformed, cancellation and memory failures. Exit 2 for usage, 1 for
  failure with no partial stdout, 0 for a checked quote. Release response,
  scanner storage, clients, catalog and profile owners after rendering.

**pricing_lookup** in `tests/catalogparity/pricing.py` uses the real CLI,
synthetic private HOME, private profile and the bounded Server, render and
Home.state pattern of `tests/model_discovery/check.py:case_success`.
Configure two instances and colliding IDs. Keep one ephemeral listener
bound through the following calls with invented models and scripted JSON.

1. Run `noko model refresh --route openrouter --source openrouter-models-api --test-loopback PORT`.
   Check one GET and independently rendered models.conf bytes including
   `source=test-loopback`, fetched time, revision and exact membership.
2. Run `noko model list --profile-dir ROOT --profile NAME` with the same
   actor and HOME. Check the expected choices and no additional request.
3. Run the complete pricing command above with the same port and grants.
   Require one additional GET, exact path, loopback Host with port, no
   credential headers or body, and a quote marked `test-loopback`.
   Compare revisions, response digest and rates. Check unchanged store
   identities and bytes. Exercise default set separately after quoting.
4. Omit the port against that test listing. In a separate synthetic HOME
   use render to seed a valid production listing and supply the port.
   Both mismatches must refuse before transport. Also reject explicit
   test source, duplicate, empty, signed, padded, zero and out-of-range
   ports, URL and credential flags. Confine process tests to the fixture
   listener with all other egress and DNS blocked. Fail closed if that
   isolation is unavailable. Use a counting dialer in Odin tests to detect
   attempted dials. Change provenance while the peer holds the response
   and require stale with no quote. A failed local connection ends there.

Separately exercise production base selection, source equality, TLS
validation and refusal with an in-process modelfetch fixture following
`fetch_with` and `tests/model_discovery/tls_client/main.odin`. Keep the
test dialer and local certificate store outside CLI dispatch. Check the
fixed production URI before substitution. No live request or production
success claim pending the source schema evidence above.

Compare the selected ID through the Miko adapter's offline plan boundary.
No turn. Compare exact different input
and output decimals, zero versus missing independently, both absent,
tiny fractions, upper bounds and one over. Reject malformed prices,
duplicate escaped keys, duplicate models, partial and stale responses,
wrong instance/route, missing grants, changed owner or revision at a
barrier, redirect, disconnect, timeout and oversize. Count zero requests
before admission, exactly one on attempted fetch, zero credentials,
launches, usage reservations and writes during quote. Show unchanged
offline choices after every failure. Keep provider replacement out of
this slice.

## Integration, ownership and evidence

A, B, C and F can proceed independently. D and E can develop against C's
typed view and callbacks in parallel. C owns their final composition.
One integrator merges A and B into `cmd/noko/service_main.odin` by exact
verb, B owns `service_serve{,_darwin}.odin` and serviceapi mode selection.
E alone adds a connector family. No reordering of main's help, records,
service key, connector or agent fallback branches. Preserve the existing
connector registration table's uniqueness and closed invalid-table behavior.
Test combined help and bad tails including Google Service, connector list,
unknown family, gmail direct and every new verb in the same binary.
Help and syntax errors must cause zero dispatches. Keep unsupported
platform stubs fail-closed. No changes to scheduling or validation tools.

For later public documentation update `guides/text/{service,connector,web,gmail,workflow,model}.md`,
corresponding help and README examples. A documents install, independent
digest verification, withdrawal, repin and receipt interpretation. B lists
visibility versus effect rights. C–E document saved snapshots, separate
checkpoint continuation, draft review, lost replies and the no-send
boundary. F documents profile, source, units, missing prices and freshness.
Preserve guide forms and old examples. Add checked example transcripts
and the import boundaries to ODIN-PACKAGES.md during implementation.

Borrow argv, plan views and decoded input only while their owners live.
Reserve and check all growth before publication, move single owners,
clear sources, release partial acquisitions in reverse order with the
original allocator and return an empty result on failure. Do not retain
arena views or shorten owning slices. Check short I/O, EINTR, sync,
close and rollback before success. Stop work, cancel transport, wake
and physically join before freeing slots, plan, callbacks, client or
HOME. Protect shared state under one lock or atomics. Wipe leases,
keys, mail buffers and tokens. Keep raw provider data, query, cursors,
mail, approval material and paths out of telemetry and diagnostics.
Use allocation failure sweeps, descriptor counts and leak checks at
each new boundary. Failures after possible effects retain uncertainty.

Use existing manifest eligibility, Gmail page and budget, Google intent,
step authority, consumed start and recovery contracts unchanged. No new
scheduler transition, accounting formula or decimal arithmetic is proposed.
Existing external-denial proofs do not prove the independent child binding.
Hand the later formal owner the implication that a start requires a live
grant, exact trusted staged bytes and the restrictive Seatbelt policy in
force at helper entry. If the intent specialization changes
the verified domain, require cross-family disjointness and at most one
draft dispatch per approval across cuts, with no send and no redispatch
from unknown. Check the combined login/refresh and page invariant if
its transition changes. Preserve all old witnesses and refusals. These
obligations and their production consumer evidence remain open.

The coordinator owns verification. Use isolated private roots and synthetic
offline peers only, deterministic barriers and actual shipped dispatch.
Replace only external endpoints or the fixture peer. Compare independent
goldens from the cited historical contracts and direct native controls,
including exact requests, results, grant refusals, restart state and effect
counts. Preserve old discovery and admission fixtures verbatim. Add
negative controls for ignored child digest, read-to-write promotion,
cross-login continuation, replayed draft marker and missing-as-zero rate.
Require the matching observable discrepancy, never a timeout or build error.
Keep existing service manifest, discovery, connector base/host, document,
Web, Google Service/auth, Gmail, workflow, model discovery, provider,
help, package, safety, sanitizer, formal and final integration gates.
Record checked commit, inputs, commands, full log paths, final exits,
peer counts, cleanup and redacted receipts per case. Missing or incomplete
evidence stays open. No compilation, test, formal run or live access was
performed for this design.
