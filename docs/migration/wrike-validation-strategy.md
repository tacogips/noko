# Standalone Wrike validation

## Decision at 9b355246e

**Keep the compiler on the full reader. The four package gates remain open.**
The smallest useful next review after the builder is a resource counterexample
and a single-source field layout. Neither licenses a parser change. In particular,
even a mathematically perfect recognizer of valid field lists can change which
plans compile when memory is scarce.

The evidence under `.riela/incoming/` has different scopes.

* `tpkg97.log` stops at workflowdescription with `forbidden vendor`. The
  trailing echo is misleading and there is no numeric task exit.
  `fpdiag97.log` shows both graphql and graphql/internal. The other three
  failures follow from imports, with no separate task verdict there.
* `wrike-extraction-plan-review.json` and `wrike-request-split-review.json`
  cover the [request split](wrike-plan-dependencies.md) and subsequently
  its [lock delta](wrike-request-lock.md). The child now exists. Operands
  imports it, preserving reader aliases and removing the second path.
  `ifplan99.log` records compile and execution status 0 for 168 tests at
  08ba858dd. That result says nothing about the remaining package failure.
* `wrike-pure-decision-review.json` accepts the observation point and
  reference in incoming `wrike-direct-equivalence.md` and conditionally
  approves only the builder move. F-2's source prerequisite is present.
  The builder is still in reader here. Metadata, reduction, limit reasoning
  and proof/switch sections remain **unapproved**. This proposal does not
  supersede those gates or the single-parser requirement.

In `mise.toml` 296 and 302–304, workflowdescription requires flowplan,
flowcore requires flowgraph, and runstate and runstore require flowcore.
The latter paths include `call_input → flowgraph/read_view → flowplan`.
All four forbid the entire vendor subtree. Flowplan's `native_wrike` imports
reader, whose query, schema and result files import the engine pinned at
`fe4816fa63e14c8694a26276130b96fc21085118`. Compiler-selected files count
even for unused procedures. Moving the builder removes none of these edges
from flowplan.

A literal call to this engine needs its implementation. No allowed shared
implementation of that call was found. Graphdoc also imports vendor. Calendar
and Google Analytics selection rules differ. A new handwritten recognizer,
schema replica, precomputed answers, copied or repackaged vendor sources,
dynamic linkage, build flags or a side process cannot satisfy this contract.
Nor can mandatory injection preserve standalone callers, or optional
injection decide both valid and invalid inputs without a real default.
Keep the existing calls until a genuinely shared implementation meets all
conditions below. No dependency or validation rule changes are proposed.

## Preserve the observation point

Keep these public signatures and calling conventions.

```odin
compile :: proc(source: []u8, bindings: []Binding, a: mem.Allocator) -> (Plan, Diagnostic)
compile_checked :: proc(source: []u8, bindings: []Binding, a: mem.Allocator) -> (Plan, Diagnostic)
compile_watched :: proc(source: []u8, window: bool, a: mem.Allocator) -> (Plan, Diagnostic)
compile_effective :: proc(source: []u8, input: ^Effective_Input, a: mem.Allocator) -> (Plan, Diagnostic)
wrike_selection :: proc(v: Wrike_View) -> (wrike.Selection, bool)
wrike_view_valid :: proc(view: Wrike_View) -> bool
wrike_node :: proc(plan: ^Plan, index: Node_Index) -> (Wrike_View, bool)
```

1. Preserve each mode's preconditions, 1 MiB source bound and
   `compile_in_mode → prepare → schema_check → schema_native → schema_wrike`
   for every definition, even unused and base definitions, before resolution,
   merging, lowering or inspection. Include direct schema entry through
   `declared_parameters`, edits through `replace_literal_text`, and the
   separate verified-bundle precondition. Keep description rights, origin,
   revision, checked compile and effective-byte recheck in order.
2. Preserve closed keys, decoded duplicates and related sites, operation,
   version 1, account, literal and type errors, 4096 decoded bytes per
   operand and the empty description exception. Keep unseen-value refusal,
   exact flags, synthetic canonical grant, effect plan flag, field containment
   scan, `spec.parse` including host and `operand_options_valid`. Public views
   can bypass source decoding. Never assume their selection is valid UTF-8.
3. On read, require `operands.direct_request(s: ^spec.Selection) ->
   (req.Request, bool)` success. Preserve scope count and operation-specific
   target matrix, 1–512 byte identifier alphabet, page parsing (only tasks.list,
   absent or 1–1000), cursor text up to 4096 and download-only safe equal
   paths (absolute, 2–1000 bytes, components 1–255 excluding dot and dot-dot).
   A populated false result grants nothing. On effects keep `effect_from`,
   explicit unresolved reader grant rejection, then `build_effect`, including
   disjoint lists, correlation, distinct matching list/get reader for
   create/update and group confirmation with no reader authority.
4. Only on read success build the bytes, then validate only if built. Keep
   `.Invalid_Value` at the operands token on false, earlier errors first,
   exact phase, spans, related sites and compiler allocation diagnostics.
   Preserve native graph exclusivity and typed arm checks. Projection and
   `wrike_node` cannot replace validation. No publication, catalog overwrite,
   credential, inspection or dispatch on rejected source.

The separately planned `reader/direct` child imports only core JSON, mem,
strings, request, spec and wire. Keep this move isolated.

```odin
// directdoc
build :: proc(r: req.Request, selection: string, allocator: mem.Allocator) -> (document, variables: string, ok: bool)
// reader
direct :: proc(r: Request, selection: string, allocator: mem.Allocator) -> (document, variables: string, ok: bool)
validate :: proc(q: Query, sink_grant: string, allocator := context.allocator) -> bool
execute :: proc(q: ^Query, allocator := context.allocator) -> ([]u8, bool)
```

Forward only direct, preserving request validation even for nonsaved callers,
all formatting, defaults, JSON key order, allocation sequence and failed
buffer behavior. Ignore both outputs on false. Keep selection, request and
effect borrows synchronous. Generated strings borrow caller arena storage
including dynamic capacity. Never delete a shortened slice. Keep the local
dynamic arena in `wrike_view_valid` with destruction on every exit, nested
scratch cleanup and response destruction with the original allocator. No
scratch, callback data or authority escapes. Publish owned source and pool
once on success, zero owner on failure. Plan views borrow until release.
Keep overwrite, export, recompile, digest and spans byte exact.

## The actual reference domain and F-1

Define D(v,s,r) by running the unchanged `wrike_selection(v)` successfully
to s, s.mode equal to Read and `direct_request(&s)` successfully to r.
Use the **same** selection for all arguments. This derives empty filters,
one matching grant, bounded contained fields and path equality. Neither
`req.valid` nor a successful direct build implies D.

For D, R builds with r and s.options[.Select] then invokes reader.validate
with that document and variables, s.grants, single true, empty operation,
zero result override, s.options[.Sink_Grant] and the same arena. No extra
predicate belongs inside R. If ever approved, the replacement boundary
would be a synchronous, non-authorizing operation in a pure Wrike child

```odin
validate_saved :: proc(r: req.Request, fields: string, grants: [spec.ID]bool,
                       sink_grant: string, a: mem.Allocator) -> bool
```

Its equivalence domain is exactly the tuples supplied by D. Retain equality
upstream even if a future implementation checks it defensively. Inside the
dry probe preserve safe decoded destination and `found == (sink_grant != "")`.
For an otherwise valid download of A to `/tmp/a` with `/tmp/b` as sink, the
isolated reader can pass with available memory. The saved constructor refuses
before building. Test both observations, plus missing, extra, unsafe and
matching sinks. Never strengthen reader.validate or infer a create grant.

## First independent review after the builder

**Try to falsify resource equivalence first.** Outside all pure closures,
freeze the pre-move reader and compare the forwarded builder, then record
allocator requests and releases for the valid tasks.get T with `id title`
from `native_service_test.odin`. Separate plan allocator, ambient context,
local arena backing, nested scratch and explicit response allocator. First
establish success, then fail each observed allocation or resize separately,
including a mount backing request and the final response copy. Compare
direct calls, public views and full compilation with identical allocator
policies. Track subsequent calls on the same budget and cleanup on refusal.
This is an offline external test proposal, independent of metadata or a
new algorithm. No production hooks.

There is a concrete distinguishing experiment. Reader sets the temporary
allocator for variables and envelope. The pin's `mount.odin` uses
`context.allocator` for its own request arena and allocates visit colors
for the 15 types in the input-cycle loop. A backing OOM there can reject
a valid document before parsing. `execute_json_policy` separately uses the
explicit allocator for a sticky-OOM arena (16 KiB blocks, 64 byte out-of-band
threshold per `ctx.odin`) and copies even the dry response out. Failure of
the final copy yields Out_Of_Memory even after dispatch. A reducer omitting
one of these demands can succeed under a policy that denies just that
request. A fixed stack buffer or arbitrary reservation changes this
experiment. The compiler's explicit allocator alone need not control those
failures. Neither unconditional mount success nor identical outcomes under
all allocators follows from logical bounds.

## Separately reviewable static layout for F-4

If a shared consumer is viable, move only the ordered output descriptors
once to `reader/output` (alias `outdef`, imports only spec). Keep reader's
private input objects, enums, arguments and callbacks. Do not add this
dependency merely to obtain a second copy of the schema. Proposed value
API, following the fixed constant arrays in
`connectors/googleanalytics/spec/googleanalytics_input_data.odin`

```odin
Wrap :: enum u8 {Invalid, Plain, Required, List_Required_Items, Required_List_Required_Items}
Ref :: struct {name: string, wrap: Wrap}
Field :: struct {name: string, result: Ref}
Root :: struct {op: spec.ID, result: Ref}
```

Export one literal string constant per object and one `[?]Field` constant
per object in current type order (Task, TaskDates, CustomFieldValue,
MetadataEntry, Folder, ProjectDetail, Attachment, DownloadedFile,
TaskConnection, PageInfo), plus `ROOTS :: [7]Root` in query order. Use
object constants for references. A pure consumer can index these values
directly. No pointer to constant-array storage is required. Preserve every
field in order, including String status and importance and list item
nullability. Keep the spec row as root spelling authority.

Use private reader adapters with these types

```odin
as_ref :: proc "contextless" (r: outdef.Ref) -> gql.Type_Ref
as_fields :: proc "contextless" (src: [$N]outdef.Field) -> [N]gql.Field_Def
```

Map the four forms in order to `gql.ty`, `ty_nn`, `ty_list_nn_items` and
`ty_nn_list_nn_items`. Reject invalid constants in structural checks and
map invalid to an empty reference refused by mount. Return a **fixed array
by value**, filling each slot in order. Only literal strings and the pin's
existing wrapper storage may be referenced. Never slice the adapter's
parameter, result or a temporary. Initialize each existing private package
array once from its corresponding constant via this adapter. Slice only
those named arrays in `types`. Place connection and page arrays before
types too. Bind each query root by constant index to the matching spec
field and adapted result, retaining the same named argument arrays and
resolve_query. Require exact positional op checks against the frozen roots.

This distinguishes constant data from package variables. The existing
`schema.odin` already initializes variables using contextless gql constructors.
No runtime calls in constant expressions, procedural enumeration at startup,
registration, init hook, self-referential returned struct, lazy cache or
per-call writes. Dependencies must run from imported spec and gql storage
to reader arrays to types and roots only. Audit the resolver function
reference for cycles. Keep `row_value` on the same three named arrays and
`shape_value` on the same types. Storage must outlive mount, callbacks and
projection, including concurrent callers. Require pinned compiler evidence
for initialization order, generic array conversion, no extra allocator
traffic and lifetime on both targets before adoption. If unsupported or
cyclic, retain the existing schema. A procedure-only catalog is insufficient.

Compare every mounted name, kind, wrapper sequence, order, argument,
default, enum, resolver binding and mount verdict to an independent frozen
baseline. Compare nested and malformed rows, nulls, lists, hidden text,
scope matching, connection and download results, allocation failures and
concurrent first calls. A static data move alone creates no new exact
algorithm or state machine and leaves the vendor edge intact.

## What would justify a reduction

A future route would require a reviewed single authoritative implementation
shared by the engine and standalone consumer, with genuine vendor-free
ownership and distribution, or explicit approval of a mechanically derived
specialization of that same semantics for standalone use. Neither artifact
nor approval exists here. A second handwritten parser remains excluded.
Do not start a reduction on the strength of the incoming sketch.

Before implementing any exact reduction require independent Lean definitions
of the pinned reference and proposed computation, proofs of the following
statements and review of their correspondence to source. Fix the gitlink,
Noko schema, builder and schema gates, compiler/core JSON revision, targets,
integer widths and allocator semantics. Assume well-formed live Odin storage,
stable bytes during each borrow, legal allocator behavior and unmodified
schema throughout. Quantify over arbitrary byte contents of supported
public views, including malformed selections, and all source/binding/mode
inputs. Do not assume parser success, UTF-8 identity, mount success or
resource sufficiency in the final theorem.

1. **Decision.** For every D(v,s,r), with successful storage operations,
   the candidate on the tuple above terminates and returns true iff R does.
   Define R independently through the original builder, wire preflight,
   envelope, mount, lex, parse, operation selection, fragment checks, all
   plans, authorization, seal, execution and response. Model each rejection,
   first error, limit kind and order, even when reader exposes only false.
   Retain the entire reader error surface for public callers. Any erased
   step needs an unreachability or observational equivalence lemma.
2. **Resources.** For every D and identical initial resource environment,
   including fallible allocators, the same observable verdict, failure
   mapping, cleanup and remaining caller-visible resource state result.
   Establish this by simulation of demands and returns on each allocator,
   including order, sizes, alignment, growth, partial failures, sticky OOM,
   copy and release, or prove indistinguishability for every allowed policy.
   Include context changes and scratch lifetimes. Bound stack, indices,
   counters and sizes before arithmetic or narrowing. Prove termination by
   byte progress and bounded descent. If a policy distinguishes the two,
   stop. Success with infinite memory and fail-closed behavior on a different
   set of allocations do not prove this theorem.
3. **Composition.** For every view, lift through failed selection, failed
   construction and unchanged effects to identical `wrike_view_valid`.
   For every enclosing call, preserve ordered diagnostics or identical
   published bytes, spans, identity, ownership and downstream observations.
   Include repeated definitions sharing a budget. Verify implementation
   correspondence separately before switching. No proof by comparing a
   candidate to itself or by assuming its grammar equals the pin.

The decision theorem needs the following specific lemmas if using the
incoming field-occurrence argument.

* Prove all seven builder images including JSON variables, wire object
  validation, marshalling and actual decoded envelope bytes or precise
  refusal. Cover escapes, controls, surrogates, replacement, invalid UTF-8
  in comments and key order. Preserve operation omission. Prove that on
  scan success and successful lex the structural braces correspond across
  that transformation, including CR/LF comments, ordinary strings, escapes,
  rejected block strings and both fixed spaces. Prove no wrapper escape,
  extra definition or argument injection, and converse reconstruction for
  every accepted insertion. Scan success alone accepts `id { title }`.
* Establish exact lex and parse correspondence in both directions for the
  nonempty inserted set. Include maximal ASCII names, commas, whitespace,
  BOM placement, aliases, reserved double underscores, absent child arguments,
  object versus leaf sets through lists, inline fragments with absent or
  exact current type condition and impossible named definitions. Prove why
  only skip/include once each with exactly one Boolean literal if argument
  can pass. No fixed variable has compatible Boolean! type. Validate skipped
  subtrees too. Prove when inclusion and ordering may be erased for the dry
  verdict, including empty child arguments and list origin.
* Induct on occurrences in walk order. A merged parent and exact response
  key must identify one reference child with the same actual field, type,
  arguments and recursive conflicts. Inline fragments retain the parent.
  Repeated objects revisit it even when skipped. Compare conflicts across
  branches and included order before any erasure. Keep full byte equality.
* Prove the exact templates and coercions. Lists declare ScopeInput! at a
  nullable scope location. Tasks also declares and uses nullable PageInput
  even when omitted. Prove one scope member, absent versus null, optional
  signed Int size and cursor, ID! gets and ID! plus String! download,
  variable usage, defaults and both request decodes. Preserve roots in order

  | Field | Result | Default insertion |
  | --- | --- | --- |
  | tasks | TaskConnection | id title inside nodes |
  | task | Task | id |
  | folders | [Folder!]! | id title |
  | folder | Folder | id |
  | attachments | [Attachment!]! | id name |
  | attachment | Attachment | id |
  | attachmentDownload | DownloadedFile! | path byteCount contentType |

  Keep explicit download selections and tasks' fixed sibling
  `pageInfo { resultCount nextPageToken }`. Prove schema mount under
  successful allocation, query kind, field resolution, grants, exclusive
  download, dummy tenant `tenant`, probe authorization, recheck and null
  resolution. Reader uses `execute_json` with one root, never the alias-
  rejecting `execute_single_json`. Preserve execution status None and
  admitted > 0 and (dispatched > 0 or outcome Data), then sink presence.
  Non-null bubbling after dispatch and all-skipped children can pass.
* Derive each inclusive budget from pin types, ctx, json, parser, coerce,
  plan and execute with reader overrides. Prove exact charging or a bound
  making each omitted check unreachable, including malformed prefixes
  before failure. Keep builder buffer cap 16 MiB, wire UTF-8/BOM, exact
  EOF, number and string checks, 32 container levels, 200000 nodes, 128
  keys per object, 512 byte token key ceiling and decoded duplicates.
  Document and variables each cap at 65536 bytes, envelope 524288, with
  document checked again after decoding. Tokens 20000 including comments,
  excluding separators and EOF. Depth 8 at parse and walk, root set 1,
  insertion 2 or tasks 3, inline and child sets add one. Source and expanded
  selections each 1000 with 5 fixed for tasks and 1 otherwise. Aliases
  256 separately at both stages, fragments 1000 including inline, direct
  roots 1 versus general 10. Charge before merging or skipping. Preserve
  container entries 1000, cumulative input nodes 10000 including JSON
  values starting at depth 1, literals and any coercion copies, raw and
  projected nodes separately 10000, response 16777216 bytes or smaller
  positive caller cap. Prove null stops traversal and bound error framing
  too. Keep engine configuration, depth and minimum response checks.

No new persistent, concurrent or recovery transition is introduced. No new
Quint model for these structural proposals or a synchronous decision.
Existing proof and replay gates remain independent.

## Coordinator acceptance, still open

* Compare the untouched pre-move oracle outside pure packages to each
  increment separately. Use external typed callers and synthetic fixtures.
  Check generated bytes and refusals, all defaults and explicit fields,
  invalid bytes, malformed endings, comments, wrapper escapes, nested aliases,
  directives, fragments, repeated and skipped conflicts, scalar/object
  mistakes and introspection. Exercise 8/9 depth, 256/257 aliases and
  1000/1001 total selections, plus each reachable byte, page, path and
  identifier boundary. Exercise larger limits through reader separately.
  Require controls catching changed charges, omitted skipped conflicts,
  alias refusal, sink conflation and Data-only success. Retain minimized
  disagreements. Finite comparisons supplement the proofs.
* Preserve all modes, catalog, calls, edits, effective description, admission,
  watch, reopen, wrong arms and allocator tests across importers. Keep CLI
  direct, operation, query/file validation before host open, identity rebuild
  before inspection and dispatch validation before reinspection. Retain
  live root and resolver checks, independent account, reader and exact create
  rights at run/resume, preview, seal, ticket, snapshot, binding, approval
  freshness, page and result caps, cancellation, uncertain delivery and
  recovery. Keep all twelve operations and tracker/correlation consumers.
* Retain check/vet, modes, safety, fatal bad-memory and applicable sanitizer
  checks. Export request, operands and builder separately without vendor or
  exact parent reader, and reader with the pin. Run original verify:packages
  through exit plus independent exports of all four closures with every
  positive requirement, companion ban and test exclusion. Include flowplan,
  nodecatalog, noderun and instancepatch. Removing vendor alone still exceeds
  flowplan's exact set of flowplan, agentaccess, datastep, statestep,
  cachepolicy, stdoutprojection and launchvalues. Even existing spec imports
  count. Preserve replay additions and linkage, replay_controls and planhost
  copy/mutation controls. Recursive reader coverage alone is insufficient.
  Retain separate Darwin runhost ban and resolve concrete host composition
  independently. No whitelist or harness edits.
* Reconcile each new browser source and edge delta independently following
  the request lock precedent, with old/new rejection controls, exact pins,
  all 14 graph cells, native exports, links and protected launch gates on
  both architectures and modes. Keep all prior design and incoming scope
  gates including Wrike query/change/admin/workflow, tracker, serviceworkflow
  discovery, native completion, peers, planhost, flowgraph, workflowdescription,
  runstate, runstore, runhost, Flowplan and WorkflowDescription Lean proofs,
  Quint invariants and refutations, directed and seeded production replays,
  flowproof and mutation witnesses, final full and release suites. Bind each
  verdict to reviewed inputs, tools, command, actual exit and complete
  persistent log path. Reopen correspondence on drift or missing evidence.

Design only. No implementation, verification run or acceptance verdict here.
