# Saved Wrike reads and the pinned decision

Source baseline `4119f630e6ef216f30a7c0288625bfee0d189e3d`. The gitlink and local checkout of `vendor/odin-graphql` both identify `fe4816fa63e14c8694a26276130b96fc21085118`. This is a design. **Proceed only with sharing the direct builder after the request extraction. Keep the compiler on the pinned reader.**

A pure decision is feasible in principle for the image of the saved direct builder. The key reduction is that every accepted selection can be represented by field occurrences at response paths, with inline fragments transparent to paths. Even skipped occurrences participate. No arbitrary executable document has to be interpreted in flowplan. This is a proposed independent specialization with substantial outstanding equivalence obligations. There is no such proven component here. Finiteness, a review of these rules and even a perfect corpus comparison do not establish equivalence.

There are two distinct constraints on adoption.

* A requirement to **invoke** the pinned implementation during standalone compilation is incompatible with the four source bans and the present API. Only an explicitly reviewed interpretation permitting identical compile-time decisions could allow this specialization. Keep the single-parser requirement in [the previous design](wrike-plan-dependencies.md) in force pending that review. The pinned engine remains mandatory for every runtime path under either interpretation.
* Even a proven pure connector package would exceed the independent exact flowplan source set. Removing vendor from four closures is a useful separate result, insufficient for integration. No gate change follows from this design.

## Observation point

Read the incoming independent scope's actionPlan together with [serviceworkflow](serviceworkflow.md) and [serviceoperations](serviceoperations.md). The older CLI's toolkit document construction, dotted paths and authorized catalog explain the operation surface. They do not define the current acceptance predicate. Preserve today's seven native reads, four writes and group deletion. Do not restore the selection-only check preceding `915dbce5`, the old byte whitelist or a projection callback. In particular a download can have an explicit selection.

The failed package path in the supplied evidence is workflowdescription → flowplan → Wrike reader → graphql → internal. Operands imports reader too, including for effect lookup. Flowcore reaches flowplan through flowgraph directly and through planhost. Runstate and runstore reach flowcore. Whole packages count, including reader's query, schema and result files. The first failure supplies no verdict for later commands.

Keep `compile(source: []u8, bindings: []Binding, a: mem.Allocator) -> (Plan, Diagnostic)` and all standalone callers, including the successful overwrite/export/recompile case in `native_service_test.odin`. Keep these paths in place.

1. Legacy, checked, watched and effective compilation enter `compile_in_mode → prepare → schema_check` after their existing preconditions. Include planhost open, watch and reopen, graph reads, catalog candidates, host admission, timeline, console, instance, web and conversion callers. Workflow description checks access and origin first, then uses checked compilation and rechecks effective bytes before executable inventory. Preserve revision checks.
2. Include `declared_parameters` directly entering schema checking for registration, calls and status, and `replace_literal_text` entering prepare for edits. Preserve the separate verified bundle edit precondition.
3. At the native descriptor's `schema_wrike`, check every definition including base and unused nodes before resolution, merging or lowering. Keep closed keys, decoded duplicates with related locations, version 1, account, host, operation, type, literal and text rules including the description exception. Preserve the 1 MiB compile source ceiling and 4096-byte decoded operand limit. Preserve `wrike_selection(Wrike_View) -> (spec.Selection, bool)`, unseen-value rejection, canonical synthetic grant, flag reconstruction, `wrike_fields_valid`, `spec.parse` and `operand_options_valid`. Keep public `wrike_view_valid(Wrike_View) -> bool` and its failure at the operands token as `.Invalid_Value`. Do not impose schema-only assumptions on independently constructed views.
4. For reads require successful `operands.direct_request`. Keep all target combinations, one scope or ID, identifier bound 512, task list alone with optional page 1–1000 and cursor up to 4096, and download alone with equal safe destination and sink (1000 bytes, components at most 255). Leave `effect_from`, explicit unresolved reader grant refusal and `build_effect` unchanged, including list disjointness, correlation, different paired reader for matching list/get, and admin confirmation. Keep native exclusivity, tag and arm checks, projection and `wrike_node` separate from full validation.

Require identical first diagnostic, phase and locations or identical successful source, spans, digest, projection and authority for the same inputs and resources. Preserve nil ownership on failure, allocator diagnostics, and no inspection, publication, registration or dispatch from rejected source. No parser argument, ambient initialization, callback, sidecar binary, generated verdict table, conditional import, copied vendor implementation or delayed admission check can satisfy this boundary.

## First independent change after request extraction

Use the existing proposal's `reader/request` child as `req`. Do not move those types again. Under `odin/connectors/wrike/reader/direct/` add package `wrike_direct` imported as `directdoc`. This child is covered by planhost's recursive reader copy. Its only dependencies are core, `../request`, `../../spec` and `../../wire`. Move **only** Noko's `reader/query.odin:direct` construction there once. Keep the reader entry as a typed forwarding procedure with unchanged parameter names, defaults and result order.

```odin
// directdoc
build :: proc(r: req.Request, selection: string, allocator: mem.Allocator) ->
    (document, variables: string, ok: bool)

// reader
direct :: proc(r: Request, selection: string, allocator: mem.Allocator) ->
    (document, variables: string, ok: bool)
```

Keep the original validity check, field substitution, whitespace, JSON writer, key order, escaping, failed-buffer flag and all failure returns. Never consume either string on false, even if populated. Preserve behavior for reader callers beyond saved inputs, including requests with filters. No new validation, dependency from operands to the builder, or flowplan call change. Keep `reader.validate`, callbacks, mount, REST builder, result conversion and schema untouched. This separates the bytes needed by a pure consumer while retaining the complete reference decision. The parent still reaches vendor.

Requests and selections borrow storage synchronously. Generated strings borrow caller arena storage, including the dynamic buffer with unused capacity. Never delete a returned slice as an exact allocation. Keep the local dynamic arena and destruction on all exits in `wrike_view_valid`, nested interpreter scratch and response destruction with the original allocator. Retain no scratch in Backing, grants or jobs. Publish owned source and pool only on full success, and borrow plan views until release. Preserve the existing allocation sequence in this move. Any later workspace must check sizes before arithmetic or narrowing, check allocations before use, reserve before publishing entries, use stable indices across growth and fail closed without partial publication.

Before any further change compare original and forwarded direct APIs in independent external consumers, including exact bytes, failed builds, allocation faults and downstream identity. Export the child closure without parent, operands, connector host or vendor, and the real reader separately with the pin present. Compare exact directories for parent versus child. Keep the original pre-move revision available to the coordinator as the independent oracle. Sharing a builder on both sides alone would hide drift. This move introduces no new exact algorithm or lifecycle.

## Reference decision and data ownership

Reference paths below are in Wrike `reader/` and the pin's `graphql/`. For a successful saved request, use the original `direct` followed on success by `validate` with exactly its document, variables, selection grants, `single = true`, sink grant and arena. Empty operation name, no result override. The probe sets tenant to `"tenant"`, records safe download presence and supplies no live resolver.

| Root | Variables used directly as arguments | Mounted result | Empty selection |
| --- | --- | --- | --- |
| tasks | scope ScopeInput!, page PageInput | TaskConnection | id title inside nodes |
| task | id ID! | Task | id |
| folders | scope ScopeInput! | [Folder!]! | id title |
| folder | id ID! | Folder | id |
| attachments | scope ScopeInput! | [Attachment!]! | id name |
| attachment | id ID! | Attachment | id |
| attachmentDownload | id ID!, destination String! | DownloadedFile! | path byteCount contentType |

The list roots accept nullable scope at the schema location. Task page is declared and referenced even when absent from JSON. The task wrapper always adds `pageInfo { resultCount nextPageToken }` beside `nodes`. Keep all other reader arguments, including filters, unchanged. No saved field can supply an additional root argument.

`query.odin:execute` bounds both strings, uses `wire.parse` on variables and requires an object, marshals the envelope, mounts the closed schema, then calls **execute_json**. Reader single sets a root budget. The vendor's separate `execute_single_json` rejects aliases and would change this decision. In `execute.odin`, follow envelope decoding, lexing, parsing, operation selection, spread checks, planning of all operations, lifecycle authorization and sealing, then execution. In `plan.odin` include declaration, variable coercion, argument compatibility, use checks and merged children. Keep `authorize_query` checking query kind, resolved field, grants, download exclusivity, decoded request validity and probe permission. `resolve_query` rechecks kind, grant and decoding, increments dispatched and returns null in dry mode.

The dry predicate is successful execution status, admitted greater than zero, (dispatched greater than zero **or** Data outcome), and download found exactly when sink is nonempty. A non-null root can bubble an output error after dispatch and still pass. All-skipped children can pass. Do not demand Data, a visible leaf or a successful provider result. Preserve the earlier exact sink equality independently.

### Later metadata step, conditional on separate review

Use a single Noko-owned catalog of the ten output objects and seven root result references in the pure child. Preserve `schema.odin` order and every field spelling, named type and outer-to-inner wrapper. Task, TaskDates, CustomFieldValue, MetadataEntry, Folder, ProjectDetail, Attachment, DownloadedFile, TaskConnection and PageInfo are objects. ID, String, Boolean and Int are leaves even through lists. Task status and importance outputs are strings. Keep the three input objects, two enums, full argument lists, resolver bindings and vendor types private to reader. Tie root identity to the existing spec rows. A possible value-only catalog interface is

```odin
Wrap :: enum u8 {Invalid, Plain, Required, List_Required_Items, Required_List_Required_Items}
Ref :: struct {name: string, wrap: Wrap}
Field :: struct {name: string, result: Ref}
object_count :: proc() -> int
object_at :: proc(index: int) -> (name: string, count: int, ok: bool)
field_at :: proc(object_index, field_index: int) -> (Field, bool)
root_at :: proc(op: spec.ID) -> (Ref, bool)
```

Return immutable literal-backed values, invalid indices or nonread rows yield zero and false. Map the four valid forms to `ty`, `ty_nn`, `ty_list_nn_items`, `ty_nn_list_nn_items` respectively. Derive reader's private static field arrays and type/root references from the same data with stable lifetime through mount and execution. Require a checked, complete mapping with no lazy mutation or per-call shared writes. Verify initialization and lifetime before adoption. Include `result.odin:row_value`'s three field arrays and `shape_value`'s recursive lookup through types, hidden token filtering and scope checks. Compare the entire ordered mounted schema, projection and mount verdict against the frozen original. If static adaptation cannot preserve those contracts, stop here. No parallel handwritten schema.

## Proposed exact reduction, before any implementation

Only after review, the proposed additional child API is

```odin
validate_saved :: proc(r: req.Request, fields: string, grants: [spec.ID]bool,
                       sink_grant: string, a: mem.Allocator) -> bool
```

Use only after both existing successful gates in `wrike_view_valid`, passing the original Select, grants and Sink_Grant. It owns no authority. Keep the containment gate mandatory, including for independent comparisons of the composed decision. Do not expose this as a general document validator. Require the saved request shape, no filters, proper grant and safe matching sink. Use `build` and the actual generated bytes. The following reduction is a proof target, not permission to remove the reference.

1. Preserve the actual variables preflight and envelope construction. Establish the exact decoded query bytes and variables as seen by the pin. Prove the core JSON round trip for the entire reachable domain or implement and prove the corresponding restricted envelope decision. Include control escapes, UTF-8, surrogate handling, invalid byte strings possible through public views, and any replacement or refusal by marshalling. Never silently assume identity or introduce a stricter text gate. Prove the anonymous query prefix and separated suffix survive. For a successful lex, the containment scan and lexer agree on structural braces. Comments end on CR or LF. Ordinary quoted strings hide braces, legal escapes consume no structural bytes (Unicode escapes have four hex digits), block strings and invalid escapes fail. No unmatched closing brace, open string or trailing comment passes the scan. Prove this over decoded bytes, including the boundaries with the fixed spaces. Thus no definition, root, argument or wrapper escape is possible. If this correspondence fails on any input, the reduction is blocked.
2. Recognize exactly one nonempty selection sequence exhausting the insertion, with the fixed surrounding operation checked as a whole. Use maximal ASCII names starting with letter or underscore, continuing also with digits. Ignore space, tab, CR, LF, commas and line comments. BOM is allowed only at document start, occupied by the fixed query. Outside comments the only other needed tokens are colon, braces, three consecutive dots, at-sign and parentheses. Other token classes cannot occur in a successful insertion under steps 3–4. A whitespace-only explicit selection is different from the empty builder default.
3. Each field is an optional alias and colon, a field name, directives and an optional nonempty child set. Reject either name starting with two underscores. Look up the actual field on the current object. No nested field takes arguments, even empty parentheses fail parsing. Require a child set exactly for object base types. An inline fragment has spread, optional literal `on` plus the exact current type, directives and a required nonempty set. It adds depth and no path segment. Named spreads have no possible definition and fail even if skipped.
4. Permit each of skip and include at most once per occurrence in either order, each with exactly one `if` argument whose value is the literal true or false. The fixed declarations contain no variable compatible with Boolean!, and no other literal kind qualifies. Validate even excluded subtrees. Inclusion can only alter child output order and visibility here. It cannot alter root dispatch. Prove erasing inclusion preserves validation, including empty argument equality and the absence of list-origin changes for child fields.
5. Maintain a bounded sequence of triples (parent index, response key, actual field) in the call arena. Start at the fixed insertion parent. For each field, find the same parent and key by exact byte comparison, using the alias when present. Require the same field on a hit, otherwise insert once. Descend using that index, also on repeated objects. Inline fragments reuse the parent. No hash approximation or sibling reset across repeated fields. Thus `id id` can pass, `x:id x:title @skip(if:true)` fails on Task, and two occurrences of Folder.project can conflict inside their merged children. The quadratic scan is bounded by 1000 occurrences. Check counters before insertion or descent.
6. Establish the fixed input and dry execution lemma separately. Decode the generated variables as one allowed scope key or ID, optional task page with only present members and signed 32-bit compatible size, or ID and destination. Preserve absent versus null, ID as string, exact cursor and destination, declaration use and compatible direct variable borrowing. Check decoded request validity with the shared typed rules, root resolution, query grant, exclusive download, path and sink predicate. Prove constant mount success for the actual schema and limits, a single included authorized root, identical second decode and null dry resolution, including non-null bubbling. Do not infer success from builder validity alone.

### Inclusive limits and accounting

Use `types.odin:DEFAULT_LIMITS`, `ctx.odin`, `parser.odin`, `json.odin`, `coerce.odin`, `plan.odin` and reader overrides together. Preserve limits even where arithmetic proves them unreachable.

| Resource | Direct limit and reason |
| --- | --- |
| Document, variables, body, response | 65,536 bytes each for the first two, 524,288 envelope bytes, 16,777,216 response bytes. Keep pre- and post-decode checks and runtime smaller result caps. |
| Tokens | 20,000. Comments cost one each, ignored separators and EOF cost zero. Bound by document bytes for this builder (4096 plus fixed text well below 1024), subject to the round-trip lemma. |
| Depth | 8 inclusive at parse and walk. Root set starts at 1. Inserted fields start at 2, or 3 inside tasks.nodes. Child sets and inline fragments each add one. Lists add no selection depth. |
| Selections | 1000 source and 1000 expanded independently, including skipped and repeated occurrences and inline fragments. Reserve 5 for tasks, nodes, pageInfo and its two leaves, otherwise 1. Without named spreads the counts coincide. |
| Aliases, fragments, roots | 256 aliases separately at source and expansion, 1000 fragment expansions including inline, one root occurrence. General reader keeps ten roots. No alias deduplication before charging. |
| Containers and input nodes | 1000 entries per applicable container, 10,000 cumulative input nodes. Each supplied variable starts at depth 1. Scope plus page has at most five JSON value nodes. No wrapped singleton, defaults or nested variable copies. At most two Boolean nodes per selection. Preserve wire preflight including depth 32, 200,000 nodes, 128 keys per object, key and duplicate checks. |
| Results | 10,000 raw and 10,000 projected nodes separately. Dry null stops before child traversal, with only fixed root response or error framing. Prove these bounds for dry execution only. |

### Proof and switch criteria

Before coding a new decision, state and prove a Lean theorem for every view and every generated byte sequence reachable through the unchanged gates. With successful allocations, the composed candidate returns true iff the original composed builder and pinned dry decision return true. Define the reference independently from the pinned source, including failed lex/parse/coercion paths. Require reviewed correspondence of that semantics to the actual pin and of the implementation to the specialization. A theorem comparing two uses of the candidate, or assuming the disputed reduction, is insufficient.

Prove both directions of containment and accepted token reduction where applicable, all seven template and input lemmas, exact budget arithmetic, termination by byte progress and bounded descent, and by induction on occurrences that each parent/key index corresponds uniquely to the reference merged child with identical type and conflicts. Prove that skipped descendants, sorting and null completion cannot change the predicate. Lift through failed earlier gates and diagnostic ordering. Treat allocator failure separately. Preserve all compiler fault sites and externally observable failures, prove checked workspace bounds and refusal on failure. Different allocations do not imply matching physical exhaustion. If identical resource-dependent outcomes cannot be established where required, leave substitution open. No new persisted, concurrent or recovering state machine is proposed. No new Quint obligation for the builder or this synchronous predicate. Existing proofs and models remain required.

## Independent acceptance, owned by the coordinator

* Keep a separately built reference from the untouched baseline and pinned engine outside pure closures. Compare original and candidate on identical synthetic inputs through public views and complete sources, recording both verdicts, generated bytes, diagnostics, identities and observable effects. Compare metadata independently before sharing it. Cover every root, default, explicit field and wrapper, names and escapes, Unicode and invalid bytes, CR/LF comments, strings, breakout attempts, directives, fragments, introspection, nested and skipped conflicts, repeated aliases, all-skipped sets and malformed/truncated tokens. Include depth 8/9, aliases 256/257, and selection totals 1000/1001 using repeated short leaves. Distinguish reachable saved limits from larger reader-only limits. Vary scopes, page omission/1/1000/1001, cursor, host, grant, wrong or unsafe sinks, writer and admin denials. Keep minimized discrepancies as regressions. Require negative controls detecting altered budgets, dropped skipped conflicts, alias bans and incorrect dry outcome handling. Samples complement the universal argument.
* Exercise all compile modes, declaration/edit paths, catalog overwrite refusal, description and effective checks, wrong arms, caller overwrite, release, export, reopen, allocation failures and zero profile/credential/dispatch observations on invalid input. Preserve CLI direct, operation and query/file forms through `wrike_query_args → validate_query` before host open. Keep snapshot rights, grant matching, preview, approval freshness, ticket, seal and live checks. Binding via `native_wrike_identity → read_identity` rebuilds and validates before inspect and commits exact document, variables and sink with owner and binding. Dispatch via `native_wrike_read` repeats validation before inspect. Preserve query reinspection, all-root authorization, resolver reauthorization, page and sink rights, selected result bounds, cancellation, loss and recovery. Keep tracker and correlation consumers on the real reader.
* Retain check/vet, importer, safety and fatal bad-memory checks, original package task through exit and separate compiler exports for all four banned closures with every positive requirement and companion exclusion. Check flowplan, nodecatalog, noderun and instancepatch too. Preserve flowplan's exact compiler set (flowplan, agentaccess, datastep, statestep, cachepolicy, stdoutprojection, launchvalues), replay additions and linkage, replay and planhost mutation copy controls, browser launch edges and hash, and runhost's independent Darwin vendor restriction. Existing connector imports, manifest reconciliation and concrete runhost composition need independent production resolution. No whitelist, staging trick or verifier edit.
* Keep all gates in the previous design and incoming actionPlan, including Wrike query/change/admin/workflow, tracker, serviceworkflow discovery, native completion, package and host fixtures, flowproof, Lean proofs, Quint checks and refutations, production replays, mutation witnesses and final full integration. Record checked revisions, complete log paths and final exit statuses. Reopen correspondence on engine, schema, toolchain, builder or gate-input drift. Require independent review before any switch. No implementation, proof, execution or passing verification evidence is claimed here.
