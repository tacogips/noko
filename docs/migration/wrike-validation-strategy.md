# Standalone Wrike validation

## Decision for review at 56b42f202

**Specialize only the seven generated saved reads. Keep the compiler on
the full reader pending approval and proof. All four package gates are open.**
The coordinator selected one bounded, typed field-selection check shared
by standalone compilation and saved worker preparation. Its language must
be exactly the restriction of the pinned decision to the image defined
below. There is no second generic parser, independent grammar, schema
replica, document AST API, variable language, interpreter or REST executor.

The distinction matters for three tracked contracts.

* [Flowplan](../../odin/flowplan/design.md) requires headless compilation
  with the supplied allocator, no ambient allocator or callbacks, bounded
  storage and first failure. The standalone caller in
  `native_service_test.odin` must still compile, overwrite, export and
  recompile. The current read probe's ambient scratch is a discrepancy
  to remove on that branch. It grants no exception for new code.
* [Service workflow](serviceworkflow.md) retains the existing CLI alias
  parser, typed builders before credentials, closed literals and canonical
  rights. Saved operands cannot supply documents, variables or multiple
  roots. Preserve the entire accepted selection language, including cases
  beyond the examples, and all refusals hardened by the containment scan.
* [Service operations](serviceoperations.md), [integration parity](parity-integrations.md)
  and the [user guide](../connectors/wrike.md) require the pinned parser
  and closed schema for translation, expanded grants before dispatch and
  the same checked executor on run and resume. Every real document still
  goes through that engine, including live direct reads. Preserve the full
  dry reference independently too.

This revises the resource and policy proposals reviewed in
`wrike-standalone-resource-strategy-review.json` using
`feasible-wrike-validation-options.json`. Explicit review must accept the
specialization as satisfying the single-parser rule for standalone saved
validation alone before replacing literal invocation there. Selection for
review grants no implementation approval. Handwritten bounded evaluation
and emitted restricted tables have the same proof and correspondence burden.
Mechanical generation is optional. If literal invocation remains required,
keep the existing edge open pending an approved shared upstream solution.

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
  This baseline still defines direct in reader.
  Builder change `65f5f2095` is separately under test. Assume neither
  integration nor acceptance. Metadata, reduction, limit reasoning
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
and Google Analytics selection rules differ. An independent recognizer,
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
   version 1, 64-byte account limit, literal and type errors, 4096 decoded bytes per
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
4. In the reference only on read success build the bytes, then validate
   only if built. Preserve this short circuit in the specialized decision. Keep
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
effect borrows synchronous. The direct pair is for arena use. The caller owns the
arena through the last use of both strings, including failed partial
builds and JSON temporaries. The variables string views a dynamic buffer
whose capacity it cannot convey. Never free it as an exact allocation.
Keep the existing allocator API and lifetime requirements for other callers.
In the reference and forwarding change, destroy the local dynamic arena
in `wrike_view_valid` on every exit. Keep reader scratch local, destroy the
engine response with its original allocator and preserve the separately
owned live body copy. The dry probe returns no body. No scratch, callback
data or authority escapes. Publish owned source and pool once on success,
zero owner on failure. Plan views borrow until release. Keep overwrite,
export, recompile, digest and spans byte exact.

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
would be a synchronous, non-authorizing operation in the existing pure
`reader/request` package

```odin
validate_saved :: proc(r: Request, fields: string, grants: [spec.ID]bool,
                       sink_grant: string) -> bool
```

Its equivalence domain is exactly the tuples supplied by D. Retain equality
upstream even if a future implementation checks it defensively. Inside the
dry probe preserve safe decoded destination and `found == (sink_grant != "")`.
For an otherwise valid download of A to `/tmp/a` with `/tmp/b` as sink, the
isolated reader can pass with available memory. The saved constructor refuses
before building. Test both observations, plus missing, extra, unsafe and
matching sinks. Never strengthen reader.validate or infer a create grant.

## Shared decision and ownership

After separate approval, replace only the successful read continuation
in `flowplan/native_wrike.odin` with `req.validate_saved`. Keep the
`wrike_selection` and `direct_request` checks there. Remove the parent
reader import only at the final switch. The proposed checker consumes
borrowed bytes synchronously and returns only a bool. It uses the seven
template descriptors, walks the inserted bytes or default under the
derived object type, and accounts for fixed context and all limits below.
It may omit physical construction only where proved equivalent.

At the saved worker in `runhost/wrike_darwin.odin`, after
`native_wrike_grant`, selection and successful reconstruction, have a
saved-only reader entry run that same checker over the same tuple before
calling ordinary `direct` with the worker allocator. Preserve refusal on
failure, the independently matched `grant.create_grant` in Query_Options,
full `validate_query` before inspect and query reinspection. Keep the
worker arena alive through consumption. No permission bit or cached result
travels with the plan. Never infer saved provenance from `single`.
Leave `read_identity` rebuilding and validating before inspect and committing
the actual bytes. Keep CLI direct, query/file, lookup, tracker and arbitrary
reader callers outside the specialization. Never add an early selection
check to public direct or put the checker inside the reference oracle.

Use fixed, invocation-local scratch with no heap or ambient arena on the
specialized read path. Keep existing effect arena initialization and
destruction on the effect path under separate ownership. Use checked byte
spans, at most eight active set frames and at most 1000 merged field slots
plus a distinguished parent sentinel. Intern by parent index and complete
response-key bytes. Retain field identity, type and included order. Reuse
the same child for repeated objects and parent for inline fragments, even
under exclusion. Bound lookup work by the fixed occurrence limit and
charged name bytes. Prove offset mapping through any envelope transformation
before borrowing original spans. Check capacity, subtraction, addition,
products and narrowing before use. Prove actual frame sizes, call stack
and lifetimes on both targets, including default storage and refusal paths.
No input-sized stack, shared mutable workspace or unchecked growth.

Preserve the 8 MiB Preparation including tape, 2 MiB Backing and
12,853,248-byte compiler budget excluding overhead, with size assertions.
If fixed stack use cannot be justified, reopen layout review. A bounded
scratch member must fit existing Preparation and budget, be wired through
both `prepare` and `declared_parameters`, and still leave a bounded
standalone public view and worker solution. No hidden allocator fallback.

## Actual failure contract and offline witness

Compare decisions exactly when storage operations succeed. At every actual
failure require bounded, leak-free refusal and the existing diagnostic at
that site. Preserve oversize then empty source before nil allocator
(Syntax Limit, Invalid_Json, Out_Of_Memory respectively). Preparation or
Backing allocation failure returns nil Plan and Resolution Out_Of_Memory.
A compiler schema allocation failure must set `Schema.allocation_failed`
for both schema callers, including Out_Of_Memory in parameter discovery.
Ordinary invalid operands and an actual failed reference build or probe
return false and map to operand Invalid_Value in schema. Never retry into
success. Preserve earlier diagnostics. Clear sensitive storage, unwind
partial owners in reverse with original pointers, sizes and allocators,
zero partial Backing, leave no live allocation or publication and retain
nil-safe repeated release.

After builder integration only, characterize this offline outside pure
closures with no production hooks. Compare the frozen pre-move builder
with forwarding for exact requests, resizes, order, bytes, failures and
cleanup. Use tasks.get T with `id title` from `native_service_test.odin`
through direct calls, public views and compilation. Separate supplied
compiler allocator, ambient context, arena backing, reader scratch and
explicit response allocator. Measure each successful baseline and fail
every actual allocation and resize in turn. Keep the compiler sweeps in
`plan_test.odin`, `native_service_test.odin` and `command_test.odin` and
every independently asserted count including `native_social_test.odin`.

Mount's visit storage for 15 types uses ambient backing. The engine's
sticky-OOM request arena and final dry-response copy use the explicit
allocator. Denying one such request can make the reference refuse where
fixed scratch succeeds. Record this distinction. Private request ordinals,
matching remaining allocator budgets and simulated vendor allocations are
outside the specialization contract. The witness gates forwarding parity
and actual failure safety only.

## Ordered typed schema and templates, separately gated

Use `reader/request` (alias `req`) for the shared values, retaining its
spec-only repository dependency. Reader and the proposed direct child
already need the request type. Avoid a new output package. Keep private
inputs, enums, argument arrays and callbacks in reader. Proposed value API

```odin
Wrap :: enum u8 {Invalid, Plain, Required, List_Required_Items, Required_List_Required_Items}
Ref :: struct {name: string, wrap: Wrap}
Field :: struct {name: string, result: Ref}
Form :: enum u8 {Invalid, Get, Scope, Paged_Scope, Download}
Root :: struct {op: spec.ID, result: Ref, form: Form, defaults: string}
```

Define one literal name and one fixed constant field array per object in
type order (Task, TaskDates, CustomFieldValue, MetadataEntry, Folder,
ProjectDetail, Attachment, DownloadedFile, TaskConnection, PageInfo).
Keep every field in order, including String status and importance and
list item nullability. Use object constants for references. Use one
`ROOTS :: [7]Root` in query order and one template per form for declaration,
argument references and surrounding spaces and braces. Paged_Scope wraps
nodes and the fixed pageInfo sibling. Derive the insertion type from
the result or its nodes field. Index constants by value. Share defaults
and templates with the direct child in a separate byte-parity change,
preserving arbitrary selection insertion, variable encoding and allocation
behavior. Google Analytics `INPUT_DATA :: []Model` is a slice constant.
It supplies no evidence for fixed-array initialization.

Use private reader adapters with these types

```odin
as_ref :: proc "contextless" (r: req.Ref) -> gql.Type_Ref
as_fields :: proc "contextless" (src: [$N]req.Field) -> [N]gql.Field_Def
```

Map the four valid Wrap values in order to `gql.ty`, `ty_nn`, `ty_list_nn_items` and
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

Root spellings come from `spec.get(op).field`. `spec.TABLE := [ID]Row`
is a package variable. Its initialization must precede reader query root
initialization. Never evaluate that lookup in a constant expression. The existing
`schema.odin` already initializes variables using contextless gql constructors.
No runtime calls in constant expressions, procedural enumeration at startup,
registration, init hook, self-referential returned struct, lazy cache or
per-call writes. Dependencies must run from imported spec and gql storage
to reader arrays to types and roots only. Audit the resolver function
reference for cycles. Keep `row_value` on the same three named arrays and
`shape_value` on the same types. Storage must outlive mount, callbacks and
projection, including concurrent callers. Require pinned compiler evidence
for initialization order, generic array conversion, no extra allocator
traffic and lifetime on Darwin arm64 and amd64 before adoption.
If unsupported or cyclic, retain the existing schema. A procedure-only catalog is insufficient.

Compare every mounted name, kind, wrapper sequence, order, argument,
default, enum, resolver binding and mount verdict to an independent frozen
baseline. Compare nested and malformed rows, nulls, lists, hidden text,
scope matching, connection and download results, allocation failures and
concurrent first calls. A static data move alone creates no new exact
algorithm or state machine and leaves the vendor edge intact.

Do not implement metadata until the builder has landed and passed its
own gates, an approved second pure consumer exists and the static layout
has independent review and pinned compiler evidence. Require independent
browser source and edge lock reconciliation for each delta even without
a new package. Neither schema nor template work authorizes a recognizer.

## First Lean unit and subsequent proof gates

Begin with a byte theorem for the generated document before JSON transport.
Use two total definitions over lists of UInt8. Reference `buildDoc` follows
the frozen `reader/query.odin:179–235` request guard and conditional
concatenation with the original literal spellings. Candidate `image`
looks up the seven typed descriptors independently and returns a prefix,
effective insertion, suffix and insertion type. Freeze the reference
independently of future shared data. For every D with supplied fields f,
prove under successful storage that the document component is exactly
`prefix ++ insertion ++ suffix`, with insertion chosen as f when nonempty
and the specified default otherwise, matching root, insertion depth and
both delimiter spaces. Prove the designated interval starts at prefix length,
ends at prefix plus insertion length, and total length fits 65536. Split on
the seven operations, derive the guard from construction, reduce literal
concatenations and use the 4096 byte bound. Include malformed byte lists.
State the first theorem with a successful witness on both sides, so
agreement by mutual refusal cannot discharge it. In Lean notation with
`Image` carrying byte lists and the typed context, the intended shape is

```lean
∀ v s r, D v s r →
  ∃ i : Image, image r.op (fields s) = some i ∧
    buildDoc r (fields s) = some (i.pre ++ i.body ++ i.post) ∧
    i.body = (if fields s = [] then frozenDefault r.op else fields s) ∧
    (i.pre.length + i.body.length + i.post.length ≤ 65536) ∧
    frozenContext r.op i
```

Define `frozenContext` by seven explicit cases fixing both surrounding
byte lists, object name and depth from the original schema and builder.
Define D from the upstream operations, independent of either document
function. No admitted bridge, shared template oracle or new axiom.
Compare boundary vectors to frozen direct and mutate a wrapper space and
tasks sibling independently. This unit establishes neither variables
success nor lexical containment. Next prove variable construction and
envelope decoding before relating any field walk to the raw insertion.

Before implementing any exact reduction require independent Lean definitions
of the pinned reference and proposed computation, proofs of the following
statements and review of their correspondence to source. Fix the gitlink,
Noko schema, builder and schema gates, compiler/core JSON revision, targets,
integer widths and allocator semantics. Assume well-formed live Odin storage,
stable bytes during each borrow, legal allocator behavior and unmodified
schema throughout. Quantify over arbitrary byte contents of supported
public views, including malformed selections, and all source/binding/mode
inputs. Derive mount and parsing outcomes. Assume no UTF-8 identity.
Treat actual allocation failure separately from semantic rejection.

1. **Decision.** For every D(v,s,r), with successful storage operations,
   the candidate on the tuple above terminates and returns true iff R does.
   Define R independently through the original builder, wire preflight,
   envelope, mount, lex, parse, operation selection, fragment checks, all
   plans, authorization, seal, execution and response. Model each rejection,
   first error, limit kind and order, even when reader exposes only false.
   Retain the entire reader error surface for public callers. Any erased
   step needs an unreachability or observational equivalence lemma.
2. **Resources.** Prove byte progress and bounded descent, work, stack,
   workspace, indices and counters within the bounds above, including
   malformed prefixes. Prove failure propagation at actual fallible steps.
   Audit ownership and verify native cleanup and diagnostic mapping with
   fault injection separately. Existing Flowplan arithmetic proofs do not
   cover lexing, reader equivalence or allocator unwinding.
3. **Composition.** With successful storage, lift through failed selection,
   failed construction and unchanged effects to identical `wrike_view_valid`
   for every view. Preserve ordered diagnostics or identical published
   bytes, spans, identity, ownership and downstream observations for every
   enclosing call. Include repeated definitions. Handle first actual
   failure separately under the resource contract. Verify implementation
   correspondence separately before switching. No proof by comparing a
   candidate to itself or by assuming its grammar equals the pin.

For the merge proof relate the pin's ordered Pnode children in
`plan.odin:437–589` to occupied candidate slots by a parent-preserving
bijection after each walk prefix. Prove fresh insertion, compatible reuse
and conflicting refusal in both directions, including first included
sequence and argument origin. Require `x:id x:id` to merge and `x:id x:title`
and `dates { x:start } dates { x:due }` on Task to conflict even when
one occurrence is skipped. Then discharge the following obligations.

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

## Order of independent decisions

1. Freeze the original reader and builder outside the pure closures.
   Review the policy and resource contract separately. Keep builder
   integration and the post-integration witness independent of Lean work.
2. Prove the restricted computation against the frozen source before
   implementing it. Use its concrete descriptor consumer in the review
   of schema ownership. Demonstrate static adaptation in isolation first.
   If the second consumer or compiler evidence is missing, leave metadata
   in reader. Never land a duplicate table to bootstrap the checker.
3. Require separate approvals for metadata, template adaptation and
   restricted evaluation. Stage their integration with the approved pure
   consumer off the compiler path. Compare each increment to the frozen
   baseline, including independent source correspondence and lock deltas.
   Keep worker adoption and the final compiler switch separately reviewed.
   No partial check may replace a full validation. On disagreement retain
   the original path, minimize the case and reopen the affected proof.
4. Removing the parent import targets the four vendor paths only. The exact
   flowplan closure would require separate ownership work across native
   families, preserving nominal public types and inverting dependencies
   without cycles. No solution to that or Darwin host composition is
   assumed here.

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
