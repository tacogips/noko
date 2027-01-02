# Saved Wrike variable bytes

## Decision requested

Review one proof about the variables component of `reader.direct` at
`6071ec2f94b18b39746491bca8d9c0a16999dc60`. Stop at its returned bytes and
success bit, before `reader.validate`. Keep
[the validation strategy](wrike-validation-strategy.md) in force.
[WrikeDocument.generatedDocumentImage](../../odin/flowplan/proofs/WrikeDocument.lean)
already covers the document component through concatenation. Its abstract
request tail and guard alone imply no cursor, target or sink property.
Preserve that theorem, its independent fixtures and controls unchanged.

This unit adds no production API, package, import, ABI, parser, schema,
authorization or compiler switch. Prove and independently review it before
any new Odin for this unit. The first native work would be external tests
only. No new state transition or Quint obligation arises.

## Observation and owners

Use these existing calls in order in [native_wrike](../../odin/flowplan/native_wrike.odin).
Names on the left identify the importing caller's package aliases.

```odin
plan.wrike_selection :: proc(v: plan.Wrike_View) -> (spec.Selection, bool)
operands.direct_request :: proc(s: ^spec.Selection) -> (req.Request, bool)
req.valid :: proc(r: req.Request) -> bool
reader.direct :: proc(r: reader.Request, selection: string, allocator: mem.Allocator) -> (document, variables: string, ok: bool)
reader.validate :: proc(q: reader.Query, sink_grant: string, allocator := context.allocator) -> bool
reader.execute :: proc(q: ^reader.Query, allocator := context.allocator) -> ([]u8, bool)
wire.parse :: proc(source: string, limit: int, allocator: mem.Allocator) -> (json.Value, bool)
```

`reader.Request` aliases `reader/request.Request` with op spec.ID, target
spec.Target (kind, id), page_size int, cursor and destination strings and
filters req.Filters. The unrelated REST `reader.build` and response
`wire.envelope` have no part here. D means successful selection of v as s,
s.mode Read and successful direct_request of that very s as r. Pass r and
s.options[.Select] to direct. Ignore both outputs on false, even if populated.
Only on true pass the pair, s.grants, single true, empty operation and zero
result override to validate with s.options[.Sink_Grant] and the same allocator.
Keep effect handling and every earlier source, account, version, duplicate,
literal, containment, flag, host, grant and shape check in place. Preserve
short circuit, operands Invalid_Value location, diagnostic precedence and
allocation diagnostics of both schema callers. No publication on failure.

Borrow stable view, selection and request data synchronously through last
use. Plan views expire on release. Flowplan owns its local dynamic arena
through validation and destroys it on every exit. Keep the direct allocator
alive for concatenation, temporary encodings and every buffer resize,
including partial failures. The returned variables string views dynamic
storage without capacity. Never delete it as an exact allocation. Reader
owns a separate local scratch arena for parsed maps, envelope and temporary
values. Keep probe context and interpreter live through callbacks, destroy
the engine response with the supplied allocator on all paths and preserve
the separately owned live copy. Dry success returns no body. No scratch
escapes. The existing ambient backing discrepancy remains open.

## Derive the saved inputs

Freeze [spec](../../odin/connectors/wrike/spec/spec.odin), its cli.odin,
[operands](../../odin/connectors/wrike/operands/operands.odin) and
[request](../../odin/connectors/wrike/reader/request/types.odin).
The saved account is the profile. Only the Tenant option supplies accountId.
Unseen options must be empty, seen read operands nonempty and at most
4096 bytes each. Selection bytes can be malformed even after the containment
scan. They never enter variables. No supplied variables or filter map.

* Read lists require exactly one seen scope and no ID. In constructor
  order Tenant, Folder, Project, Space, Task map to Account, Folder,
  Project, Space, Task. Tasks_List permits Account/Folder/Project/Space,
  Folders_List Account/Folder/Space, Attachments_List Account/Folder/Project/Task.
  Gets and download require ID and no scope. Tasks_Get uses Task,
  Folders_Get Folder and both attachment singletons Attachment. All IDs
  are 1–512 bytes of ASCII letters, digits, hyphen or underscore.
* Only Tasks_List can page. Absent size gives zero. Seen size uses the
  actual `strconv.parse_uint(text, 10)` success and range 1–1000 before
  conversion to int. Preserve its spelling rules and consumption behavior.
  Serialize the resulting integer. Cursor absence gives empty. Present
  cursor passes spec.text at 4096 bytes, valid UTF-8 excluding bytes
  00–1F and 7F. Quote and backslash remain legal.
* Only Attachments_Download has a nonempty destination and seen sink.
  Require byte equality and spec.safe_path on the destination, leading
  slash, 2–1000 bytes passing text, each slash-delimited component 1–255
  bytes excluding dot and dot-dot. No path normalization. All filters
  start zero. A false final valid/sink conjunction may return a filled r.
  Stop there. In isolation req.valid demands destination presence for
  download but does not check path safety or sink equality. Public direct
  also accepts some filtered requests and emits no filters. Preserve both
  distinctions.

## Exact constructor image

Freeze [reader/query.odin](../../odin/connectors/wrike/reader/query.odin)
direct and [wire.put](../../odin/connectors/wrike/wire/wire.odin).
All punctuation below is literal ASCII with no whitespace or terminator.
Use byte concatenation. Q(x) denotes exactly the **whole quoted byte
result** of `json.marshal(x, {}, allocator)` for Odin string x, or failure.
N(n) is that call for int n, unquoted decimal on the saved positive range.
These are pinned dev-2026-12 core operations. No URL encoding, GraphQL
escaping, interpolation of raw values, re-quoting of encoded bytes or
normalization. Distinguish a literal backslash followed by n from LF.

```text
K(Account) = "accountId"     K(Folder) = "folderId"
K(Project) = "projectId"     K(Space)  = "spaceId"    K(Task) = "taskId"

three gets      {"id": ++ Q(id) ++ }
download        {"id": ++ Q(id) ++ ,"destination": ++ Q(destination) ++ }
three lists     {"scope":{ ++ K(kind) ++ : ++ Q(id) ++ } ++ P ++ }

P(0, empty)     empty byte list
P(n, empty)     ,"page":{"pageSize": ++ N(n) ++ }
P(0, c)         ,"page":{"nextPageToken": ++ Q(c) ++ }
P(n, c)         ,"page":{"pageSize": ++ N(n) ++ ,"nextPageToken": ++ Q(c) ++ }
```

Here K includes quotes, n is positive, c nonempty. Only tasks can reach
the last three rows. Omission never emits null, zero, an empty string or
an empty page. The document still declares and uses page on every tasks
list. Order is observable even where JSON object equality hides it.

Model the reference as the actual branch sequence. Invalid request and
failed document concatenation return two empty strings and false before
any variable writes. Initialize an empty Buffer with the supplied allocator.
Write opening brace, then use listing and the kind switch (unknown returns
empty pair and false), or the id branch with destination iff nonempty.
String marshal precedes its optional comma and key. On error latch failed
and return from the helper only. Integer marshal error returns empty pair
and false immediately. Each put checks each part against 16777216 minus
current length before append. Excess or append error latches failure,
possibly after partial writes. Later puts do nothing, later marshals may
still run. After closing brace return doc, buffer view and !failed. Preserve
actual failure behavior separately from equality under successful storage.
The 65536 limit belongs to execute.

## Small proof before Odin

Propose `odin/flowplan/proofs/WrikeVariables.lean` beside WrikeDocument,
using its Bytes = List UInt8 and ReadOp. No native binding. Instantiate
its Upstream with the parsed options and seen bits in S and a concrete
R carrying target kind, id, signed size, cursor and destination with
filters zero by construction. Retain residual selection as a parameter
uniformly, including malformed fields. Implement requestRest with the
scope loop, singleton mapping, page parse result and copies above,
requestValidRest with the concrete target, identifier, paging, text and
destination guards, and sinkValid with presence, equality and safety.
Use a parameter for the upstream parse_uint result with the range check
inside the definition. Similarly isolate UTF-8 validity as an upstream
predicate shared by text checks. Neither can supply output bytes. Derive
the needed facts by unfolding directRequest on success. Do not quantify
over unrestricted requestValidRest and assume it enforces these facts.

Use these Lean types (R is the request tail, U the instantiated upstream,
B is Bytes). A codec records scalar observations only.

```lean
Codec.str : B → Option B
Codec.num : Int → Option B
buildVars : Codec → Request R → Option B
varImage : Codec → Request R → Option B
```

buildVars projects the guarded successful-document continuation above,
including sticky failure and checked writes. varImage independently
enumerates the seven operations, complete key literals and four page
layouts with whole byte concatenations. Share only input types, scalar
observations and upstream facts. No shared key mapper, page helper, writer
or derived expectations. Compare only on D. Define AtomsOK independently
as successful str for id and each present cursor/destination with result
length ≤ 2 + 6 times its input byte length, and successful num for a
positive size with length 1–4. Require only calls used. Define CallsFail
as at least one such call returning none. State both obligations for all
instantiated U, views, selections, requests and codecs under successful
storage and document concatenation.

```lean
D U v s r → AtomsOK e r →
  ∃ b, buildVars e r = some b ∧ varImage e r = some b ∧
       0 < b.length ∧ b.length ≤ 65536
D U v s r → CallsFail e r →
  buildVars e r = none ∧ varImage e r = none
```

Also show invalid direct guard implies buildVars none. Prove the success
witness by operation, allowed target and page presence cases. Bound fixed
punctuation and keys by 128 bytes, each prefix by the complete length,
and use even the loose sum 128 + 4 + 6 + 6 × (512 + 4096 + 1000).
Derive cap safety before subtraction and addition. Exhibit concrete
successful upstream witnesses for every op and page case. Combine with
generatedDocumentImage for the same r and s.fields. No proof by mutual
refusal, assumed final image, admits or new axioms.

This proves framing conditional on scalar results. **Keep scalar
correspondence open** until an independent source review and lemma for
the pinned core establish actual Q and N bytes and success or precise
failure on this domain. The checkout pins the toolchain but does not
contain its core marshal implementation. Freeze its source revision,
options and integer widths before claiming escape spelling for slash,
HTML punctuation, non-ASCII, U+2028/U+2029 or replacement. Check quote
as 5C 22 and backslash as 5C 5C, decimal digits and the expansion bound
against that source. If any case differs, retain the actual outcome and
reopen the affected claim. No free codec assumption can close the full
variable image. No generic JSON implementation is needed in production.

## Subsequent transport and decision gates

Keep these separate from framing. Prove each transformation on the
generated image before using raw insertion offsets or eliding any step.

1. execute refuses nil query or authorizer, empty document, document or
   variables over 65536 bytes or invalid nonempty operation identifier.
   Nonempty variables must pass wire.parse at 65536 and yield an object.
   Require valid UTF-8, no leading BOM, strict JSON token preflight,
   exact EOF offset, then successful core parse. Preserve 200000 value
   nodes, 32 container levels, 128 keys per object, 512 bytes per raw
   key token including quotes, valid UTF-8 decoded keys and no decoded
   duplicates. Check raw controls, allowed escapes, four hex digits and
   paired surrogates, fully consumed i64 or finite f64. Empty variables
   bypass parsing outside D. Prove the actual parsed strings and number
   tags, including any transformations. A valid JSON spelling alone
   cannot establish core decoding.
2. Marshal the scratch struct with query equal to the generated document,
   operationName omitted for empty operation and variables the parsed
   json.Value object. Fail on marshal error. Logical shape is
   `{"query":<quoted document>,"variables":<object>}`. Preserve actual
   struct and map emission behavior. Account for every possible map
   order or prove the order fixed before claiming byte equality. Never
   splice the original variables string. Mount the reader's types and
   query_roots with authorize_query, then use execute_json on mount
   success. Keep the pin `fe4816fa63e14c8694a26276130b96fc21085118`.
3. In the pin's graphql/json.odin decode_envelope checks body ≤ 524288
   then UTF-8, one object, required string query, unique known keys and
   exact end after JSON whitespace. operationName accepts null or string,
   variables null or object when present. Generated operation is absent.
   Retain decoded duplicate checks, strict strings including surrogate
   pairing, number classification and first error. The variables map is
   structural. Values start at depth 1, children at 2, at most five
   charged JSON nodes for scope plus full page. Preserve depth 8, 1000
   entries per container and 10000 cumulative input nodes including
   later charges. run_pipeline checks decoded query ≤ 65536 before lex.
   Prove exact decoded bytes or first refusal for malformed public fields
   even inside comments, NUL, CR/LF, invalid UTF-8 and literal replacement
   characters. Distinguish replacement by the encoder from rejection by
   the decoder. Re-establish both delimiter spaces and containment after
   transport. No UTF-8 identity premise.
4. [reader/schema.odin](../../odin/connectors/wrike/reader/schema.odin)
   owns the mounted schema, spec owns roles, fields and targets, and the
   pinned engine owns parsing, planning, coercion and execution. Keep
   ScopeInput! at nullable scope, nullable PageInput including omission,
   ID! gets and ID! plus String! download. Prove absent versus null,
   variable uses, defaults, signed Int, both decode_request calls and
   req.valid. Retain every lexical, merge, skipped-field, root, response
   and resource gate in the strategy. Preserve query kind, grants,
   exclusive download, dummy tenant, safe decoded path probe, recheck,
   seal and null resolution. Dry success requires execution status None,
   admitted > 0 and (dispatched > 0 or Data), then found equals sink
   nonemptiness. A dispatched non-null output failure can pass. An
   isolated safe download with different nonempty sink can pass here
   even though saved construction refuses it. No create right follows.

## Independent evidence requested

Follow [document_contract](../../tests/wrike/document_contract/document_test.odin)
in a separate external tests/wrike/variable_contract package after proof
review. Use version 1, account demo and matching seen bits. Assert each
stage's bool and typed request before comparing complete literal bytes
and lengths from direct. Repeat with default, explicit and scan-admitted
malformed Select from the document fixtures. No expectation generated
by direct, spec tables, marshal, parsed object equality or Lean output.

| Saved input | Expected constructor bytes |
| --- | --- |
| Tasks_List Tenant X | `{"scope":{"accountId":"X"}}` |
| Tasks_List Folder F size 1 | `{"scope":{"folderId":"F"},"page":{"pageSize":1}}` |
| Tasks_List Space S cursor a"b\c | `{"scope":{"spaceId":"S"},"page":{"nextPageToken":"a\"b\\c"}}` |
| Tasks_List Project P size 1000 cursor next+? x | `{"scope":{"projectId":"P"},"page":{"pageSize":1000,"nextPageToken":"next+? x"}}` |
| Tasks_Get T | `{"id":"T"}` |
| Folders_List Space S | `{"scope":{"spaceId":"S"}}` |
| Folders_Get F | `{"id":"F"}` |
| Attachments_List Task T | `{"scope":{"taskId":"T"}}` |
| Attachments_Get A | `{"id":"A"}` |
| Attachments_Download A destination and sink /tmp/a"b\c | `{"id":"A","destination":"/tmp/a\"b\\c"}` |

Add all remaining permitted scope pairs, IDs 1/512 versus empty/513 and
punctuation, seen empty versus absent, hidden values, zero/two scopes,
wrong targets, forbidden paging, sizes 0/1001, bad digits and overflow.
Check parse spelling probes separately. Use 4095/4096/4097 cursor bytes,
repeated quotes, literal backslash-u sequences, multibyte boundaries,
controls, DEL, malformed UTF-8, paths 2/1000/1001, components 255/256,
empty components, relative, dot and dot-dot, missing/extra/unequal sinks.
Separate selection refusals from request refusals and isolated public
direct failures. For later transport controls use raw duplicate decoded
keys, unpaired and paired surrogate escapes, trailing input, BOM, null,
array, 65535/65536/65537 and body and decoded-query boundaries at their
actual entry points. Do not attribute arbitrary envelopes to D.

Require independent one-sided mutations of scope key, page OR to AND,
comma, size quoting, member order, omitted destination, escaping and
sticky error. A changed reference must break the witness or frozen
fixture at the intended assertion. Include failed scalar observations
and over-cap synthetic writes separately. Preserve allocator sweeps for
every actual allocation and resize, cleanup and no publication. Keep
the untouched offline oracle outside pure closures. Minimize differences
and reopen correspondence on drift.

Coordinator retains all proof, mutation, native, safety, package, lock,
replay, importer, final and release gates in the strategy, including the
four open vendor closures and both Darwin targets. Record reviewed
commit, inputs, pins, tools, commands, final numeric exits and complete
persistent log paths separately for proof, controls and native evidence.
Missing or incomplete evidence stays open. No builder move, metadata
adaptation, restricted evaluator, worker adoption or compiler replacement
is approved here. Design only. No verification run.
